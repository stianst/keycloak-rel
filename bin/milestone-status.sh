#!/bin/bash -e

REPO="keycloak/keycloak-private"
SCRIPT_DIR=$(cd "$(dirname "$0")" && pwd)
OUTPUT="$SCRIPT_DIR/../milestone-status.md"

# --- Open milestone ---
MILESTONE_JSON=$(gh api "/repos/$REPO/milestones" --method GET -F state=open --jq '.[0] // empty')
if [ -z "$MILESTONE_JSON" ]; then
  echo "No open milestone found"
  exit 1
fi
MILESTONE=$(echo "$MILESTONE_JSON" | jq -r '.title')
echo "Milestone: $MILESTONE"

# --- Issues (open + closed) ---
OPEN_ISSUES=$(gh issue list -R "$REPO" -m "$MILESTONE" -s open --json number,title,state,labels -L 200 2>/dev/null || echo '[]')
CLOSED_ISSUES=$(gh issue list -R "$REPO" -m "$MILESTONE" -s closed --json number,title,state,labels -L 200 2>/dev/null || echo '[]')
ISSUES=$(printf '%s\n%s' "$OPEN_ISSUES" "$CLOSED_ISSUES" | jq -s 'add | sort_by(.number)')
echo "Issues: $(echo "$ISSUES" | jq length)"

# --- PRs (open + merged) ---
OPEN_PRS=$(gh pr list -R "$REPO" -s open -L 200 --json number,title,baseRefName,headRefOid,state,mergeable,reviews 2>/dev/null || echo '[]')
MERGED_PRS=$(gh pr list -R "$REPO" -s merged -L 200 --json number,title,baseRefName,headRefOid,state,reviews 2>/dev/null || echo '[]')
ALL_PRS=$(printf '%s\n%s' "$OPEN_PRS" "$MERGED_PRS" | jq -s 'add')
echo "PRs: $(echo "$OPEN_PRS" | jq length) open, $(echo "$MERGED_PRS" | jq length) merged"

# --- Helpers ---
find_pr() {
  local issue_num=$1 issue_title=$2 branch=$3

  # Strategy 1: match by title prefix (e.g. [CVE-2024-XXXXX])
  if [[ "$issue_title" == \[* ]]; then
    local prefix="${issue_title%%]*}]"
    local hit
    hit=$(echo "$ALL_PRS" | jq --arg p "$prefix" --arg b "$branch" \
      'first(.[] | select(.title | startswith($p)) | select(.baseRefName == $b)) // empty')
    if [ -n "$hit" ]; then
      echo "$hit"
      return
    fi
  fi

  # Strategy 2: cross-referenced PRs from issue timeline
  local linked
  linked=$(gh api "repos/$REPO/issues/$issue_num/timeline" --paginate \
    --jq '.[] | select(type == "object") | select(.event? == "cross-referenced") | select(.source?.issue?.pull_request? != null) | .source.issue.number' 2>/dev/null | sort -un || true)

  for lp in $linked; do
    local hit
    hit=$(echo "$ALL_PRS" | jq ".[] | select(.number == $lp and .baseRefName == \"$branch\")")
    if [ -n "$hit" ]; then
      local pr_title
      pr_title=$(echo "$hit" | jq -r '.title')
      if [[ "$issue_title" == \[* ]] && [[ "$pr_title" == \[* ]]; then
        local ip="${issue_title%%]*}]"
        local pp="${pr_title%%]*}]"
        [ "$ip" != "$pp" ] && continue
      fi
      echo "$hit"
      return
    fi
  done
}

get_reviews() {
  local pr_json=$1
  echo "$pr_json" | jq -r '
    [.reviews[]? | select(.author.login != "copilot-pull-request-reviewer")] |
    group_by(.author.login) |
    map({author: .[0].author.login, state: last.state}) |
    map(
      if .state == "APPROVED" then "✅ " + .author
      elif .state == "CHANGES_REQUESTED" then "❌ " + .author
      elif .state == "DISMISSED" then "🔄 " + .author
      else "💬 " + .author
      end
    ) | join(", ") // "—"'
}

is_pr_approved() {
  local pr_json=$1
  echo "$pr_json" | jq '
    [.reviews[]? | select(.author.login != "copilot-pull-request-reviewer")] |
    group_by(.author.login) |
    map(last.state) |
    any(. == "APPROVED")'
}

check_ci() {
  local sha=$1
  local checks
  checks=$(gh api "repos/$REPO/commits/$sha/check-runs?per_page=100" 2>/dev/null || echo '{"total_count":0,"check_runs":[]}')
  local total fail pending
  total=$(echo "$checks" | jq '.total_count // 0')
  fail=$(echo "$checks" | jq '[.check_runs[]? | select(.conclusion == "failure")] | length')
  pending=$(echo "$checks" | jq '[.check_runs[]? | select(.status != "completed")] | length')

  if [ "$total" -eq 0 ] 2>/dev/null; then
    echo "—"
  elif [ "$fail" -gt 0 ] 2>/dev/null; then
    echo "❌ ${fail}/${total} failed"
  elif [ "$pending" -gt 0 ] 2>/dev/null; then
    echo "⏳ ${pending}/${total} running"
  else
    echo "✅ All passed"
  fi
}

check_tmp_branch() {
  local pr_num=$1 pr_head=$2
  local tmp_sha
  tmp_sha=$(gh api "repos/$REPO/branches/tmp%2Fpr%2F$pr_num" --jq '.commit.sha' 2>/dev/null || true)

  if [ -z "$tmp_sha" ]; then
    echo "❌ Missing"
  elif [ "$tmp_sha" == "$pr_head" ]; then
    echo "✅ Match"
  else
    echo "⚠️ Stale"
  fi
}

# --- Generate markdown ---
TMPDIR_STATUS=$(mktemp -d)
trap 'rm -rf "$TMPDIR_STATUS"' EXIT

> "$TMPDIR_STATUS/ready"
> "$TMPDIR_STATUS/partial"
> "$TMPDIR_STATUS/todo"
> "$TMPDIR_STATUS/nobackport"

TOTAL_ISSUES=0
READY_ISSUES=0
PARTIAL_ISSUES=0
TODO_ISSUES=0

for ISSUE_NUM in $(echo "$ISSUES" | jq -r '.[].number'); do
  ISSUE=$(echo "$ISSUES" | jq ".[] | select(.number == $ISSUE_NUM)")
  TITLE=$(echo "$ISSUE" | jq -r '.title')
  STATE=$(echo "$ISSUE" | jq -r '.state')
  BACKPORTS=$(echo "$ISSUE" | jq -r '[.labels[] | select(.name | startswith("backport/")) | select(.name != "backport/main") | .name] | sort | .[]')

  TOTAL_ISSUES=$((TOTAL_ISSUES + 1))

  echo "  #$ISSUE_NUM $TITLE"

  if [ -z "$BACKPORTS" ]; then
    {
      echo "## [#$ISSUE_NUM](https://github.com/$REPO/issues/$ISSUE_NUM) $TITLE"
      echo ""
      echo "_No backport labels_"
      echo ""
    } >> "$TMPDIR_STATUS/nobackport"
    continue
  fi

  ROWS=""
  HAS_ANY_PR=false
  ALL_READY=true
  BRANCH_COUNT=0

  for BP in $BACKPORTS; do
    VER="${BP#backport/}"
    BRANCH="release/$VER"
    BRANCH_COUNT=$((BRANCH_COUNT + 1))

    PR_JSON=$(find_pr "$ISSUE_NUM" "$TITLE" "$BRANCH")

    if [ -z "$PR_JSON" ] || [ "$PR_JSON" == "null" ]; then
      ALL_READY=false
      ROWS+="| \`$BRANCH\` | — | ❌ Missing | — | — | — | — |"$'\n'
      continue
    fi

    HAS_ANY_PR=true

    PN=$(echo "$PR_JSON" | jq -r '.number')
    PS=$(echo "$PR_JSON" | jq -r '.state')
    PH=$(echo "$PR_JSON" | jq -r '.headRefOid')
    PM=$(echo "$PR_JSON" | jq -r '.mergeable // "UNKNOWN"')

    # Status
    case "$PS" in
      MERGED) COL_S="✅ Merged" ;;
      OPEN)   COL_S="🔵 Open" ;;
      CLOSED) COL_S="⛔ Closed" ;;
      *)      COL_S="$PS" ;;
    esac

    # Rebase
    COL_R="—"
    if [ "$PS" == "OPEN" ]; then
      case "$PM" in
        MERGEABLE)   COL_R="✅" ;;
        CONFLICTING) COL_R="❌ Conflict" ;;
        *)           COL_R="❓" ;;
      esac
    fi

    # tmp branch
    COL_T="—"
    if [ "$PS" == "OPEN" ]; then
      COL_T=$(check_tmp_branch "$PN" "$PH")
    fi

    # CI
    COL_C="—"
    PR_CI_PASS=false
    if [ "$PS" == "OPEN" ]; then
      COL_C=$(check_ci "$PH")
      [[ "$COL_C" == "✅ All passed" ]] && PR_CI_PASS=true
    elif [ "$PS" == "MERGED" ]; then
      PR_CI_PASS=true
    fi

    # Reviews
    COL_V=$(get_reviews "$PR_JSON")
    [ -z "$COL_V" ] && COL_V="—"

    PR_APPROVED=$(is_pr_approved "$PR_JSON")

    # A PR is "ready" if merged, or if open + approved + CI passing
    if [ "$PS" == "MERGED" ]; then
      :
    elif [ "$PR_APPROVED" == "true" ] && [ "$PR_CI_PASS" == "true" ]; then
      :
    else
      ALL_READY=false
    fi

    ROWS+="| \`$BRANCH\` | [#$PN](https://github.com/$REPO/pull/$PN) | $COL_S | $COL_R | $COL_T | $COL_C | $COL_V |"$'\n'
  done

  if [ "$BRANCH_COUNT" -gt 0 ] && [ "$HAS_ANY_PR" == "true" ] && [ "$ALL_READY" == "true" ]; then
    ISSUE_STATUS="ready"
    READY_ISSUES=$((READY_ISSUES + 1))
  elif [ "$HAS_ANY_PR" == "true" ]; then
    ISSUE_STATUS="partial"
    PARTIAL_ISSUES=$((PARTIAL_ISSUES + 1))
  else
    ISSUE_STATUS="todo"
    TODO_ISSUES=$((TODO_ISSUES + 1))
  fi

  {
    echo "## $ISSUE_STATUS — [#$ISSUE_NUM](https://github.com/$REPO/issues/$ISSUE_NUM) $TITLE"
    echo ""
    echo "| Branch | PR | Status | Rebase | tmp | CI | Reviews |"
    echo "|--------|-----|--------|--------|-----|-----|---------|"
    echo -n "$ROWS"
    echo ""
  } >> "$TMPDIR_STATUS/$ISSUE_STATUS"
done

# Assemble output sorted by status
SUMMARY="**${TOTAL_ISSUES} issues:** ${READY_ISSUES} ready, ${PARTIAL_ISSUES} partial, ${TODO_ISSUES} todo"

{
  echo "# $MILESTONE"
  echo ""
  echo "_$(date -u '+%Y-%m-%d %H:%M UTC')_"
  echo ""
  echo "$SUMMARY"
  echo ""
  cat "$TMPDIR_STATUS/ready"
  cat "$TMPDIR_STATUS/partial"
  cat "$TMPDIR_STATUS/todo"
  cat "$TMPDIR_STATUS/nobackport"
} > "$OUTPUT"

echo ""
echo "$SUMMARY"
echo "Written to $OUTPUT"
