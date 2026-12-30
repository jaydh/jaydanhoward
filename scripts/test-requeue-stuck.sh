#!/usr/bin/env bash
# Tests requeue_stuck in product.sh with a stubbed gh: blocked questions are
# skipped, human-answered issues requeued, and a failing lookup fails closed.
set -uo pipefail
ROOT=$(cd "$(dirname "$0")/.." && pwd)
cd "$ROOT"
TMP=$(mktemp -d); trap 'rm -rf "$TMP"' EXIT
export LOGDIR="$TMP/logs" GH_TOKEN=x GITHUB_REPOSITORY=o/r HOME="$TMP/home"
# A builder job sets these; next_issue would skip issues outside its slot.
export AGENT_SLOTS=1 AGENT_SLOT=0
mkdir -p "$HOME"
export GIT_CONFIG_GLOBAL="$TMP/gitconfig"
# shellcheck source=scripts/product.sh
. scripts/product.sh
set +e

# Issues: 1 blocked question last, 2 human replied after question, 3 comments
# fetch succeeds but the blocked-question lookup errors (must fail closed),
# 4 already requeued once, 5 labeled needs-human. 1-3 only name the marker bare.
# 6 has watch_main comments after the question, 7 a human reply between them,
# 8 someone else's comment that only looks like watch_main's.
export AGENT_LOGIN=bot
# comments <author> <body>...: an issue's comments as gh returns them.
comments() {
  jq -nc '{comments: [$ARGS.positional | range(0; length; 2) as $i | {author: {login: .[$i]}, body: .[$i+1]}]}' --args "$@"
}
Q="Agent needs input:"$'\n\n'"which one?"
CI="CI on main failed:"$'\n'"- https://github.com/o/r/actions/runs/1"
gh() {
  local json=''
  case "$*" in
    "issue view 1 "*"startswith"*) json=$(comments bot "$Q") ;;
    "issue view 2 "*"startswith"*) json=$(comments bot "$Q" human "this one") ;;
    "issue view 6 "*"startswith"*) json=$(comments bot "$Q" bot "$CI" bot "$CI") ;;
    "issue view 7 "*"startswith"*) json=$(comments bot "$Q" human "this one" bot "$CI") ;;
    "issue view 8 "*"startswith"*) json=$(comments bot "$Q" human "$CI") ;;
  esac
  # Run the real --jq filter over the comments.
  [ -z "$json" ] || { jq -r "${@: -1}" <<<"$json"; return; }
  case "$*" in
    "run list"*) echo success ;;
    # Run the real --jq filter over the issue list.
    "issue list"*)
      jq -r "${@: -1}" <<<'[{"number":5,"labels":[{"name":"agent:needs-help"},{"name":"needs-human"}]},
        {"number":1,"labels":[]},{"number":2,"labels":[]},{"number":3,"labels":[]},{"number":4,"labels":[]},
        {"number":6,"labels":[]},{"number":7,"labels":[]},{"number":8,"labels":[]}]' ;;
    "issue view 3 "*"startswith"*) echo false; return 1 ;;
    "issue view 4 "*"--json comments"*) echo "<!-- circle-requeue -->" ;;
    # A review summary naming the marker bare is not a marker.
    "issue view "*) echo "**Review (changes)** mentions circle-requeue" ;;
    "issue comment "*) echo "requeue $3" >> "$CALLS" ;;
  esac
  return 0
}
CALLS="$TMP/calls"; : > "$CALLS"
requeue_stuck >/dev/null 2>&1
got=$(tr '\n' ' ' < "$CALLS" | sed 's/ $//')
want="requeue 2 requeue 7 requeue 8"
[ "$got" = "$want" ] || { echo "FAIL: got '$got', want '$want'" >&2; exit 1; }

# next_issue never picks a needs-human issue, even if it is also agent:ready.
gh() {
  case "$*" in
    "issue list"*) jq -r "${@: -1}" <<<'[{"number":3,"labels":[{"name":"agent:ready"},{"name":"needs-human"}]},
        {"number":6,"labels":[{"name":"agent:ready"}]}]' ;;
    *"--json body"*) echo "" ;;
  esac
}
ollama_up() { return 1; }
got=$(next_issue claude)
[ "$got" = 6 ] || { echo "FAIL: next_issue got '$got', want 6" >&2; exit 1; }

# The daily digest ends with the open needs-human issues.
gh() {
  case "$*" in
    "issue list"*"--label needs-human"*) echo "- #3 Raise maxRunners" ;;
    "issue list"*) echo 1 ;;
    "issue comment "*) cat > "$TMP/digest" ;;
  esac
  return 0
}
git() { :; }
run_model() { echo '## Digest today' > .agent/digest.md; }
mkdir "$TMP/work" && cd "$TMP/work" && digest >/dev/null 2>&1
grep -qF -- '- #3 Raise maxRunners' "$TMP/digest" || { echo "FAIL: digest lacks needs-human issues" >&2; exit 1; }
echo ok
