#!/usr/bin/env bash
# Tests owns_pr in agent.sh with a stubbed gh: Ollama owns its own PRs until
# handed off (ollama-failed, too many change requests, or a revision stranded
# while Ollama is down or paused), then Claude does.
set -uo pipefail
ROOT=$(cd "$(dirname "$0")/.." && pwd)
cd "$ROOT"
TMP=$(mktemp -d); trap 'rm -rf "$TMP"' EXIT
export LOGDIR="$TMP/logs" GH_TOKEN=x GITHUB_REPOSITORY=o/r HOME="$TMP/home"
mkdir -p "$HOME"
export GIT_CONFIG_GLOBAL="$TMP/gitconfig"
# shellcheck source=scripts/agent.sh
. scripts/agent.sh
set +e
AGENT_SLOTS=3 AGENT_SLOT=0

# PR n -> issue n. 3: claude-built; 6: ollama; 9: ollama + ollama-failed;
# 12: ollama with 4 change requests.
gh() {
  case "$*" in
    "pr view 3 "*) echo "agent/issue-3 false" ;;
    "pr view 6 "*|"pr view 9 "*|"pr view 12 "*) echo "agent/issue-$3 true" | sed "s/issue-[0-9]*/issue-$3/" ;;
  esac
  return 0
}
issue_has_label() { [ "$1" = 9 ] && [ "$2" = ollama-failed ]; }
change_requests() { if [ "$1" = 12 ]; then echo 4; else echo 0; fi; }
ollama_up() { return 0; }
ollama_paused() { return 1; }

fail=0
check() {  # check <backend> <pr> <want 0|1>
  BACKEND=$1 owns_pr "$2"; got=$?
  [ "$got" = "$3" ] || { echo "FAIL: $1 owns_pr $2 = $got, want $3" >&2; fail=1; }
}
check claude 3 0; check ollama 3 1
check claude 6 1; check ollama 6 0
check claude 9 0; check ollama 9 1
check claude 12 0; check ollama 12 1

# #888: PR n (ollama-built) has a change request of a given age; Ollama may be
# unable to act. The real jq filter runs against a fake `gh pr view`.
agent_login() { echo bot; }
ago() { date -u -d "-$1 hours" +%Y-%m-%dT%H:%M:%SZ; }
review() {  # review <author> <sha> <verdict> <hours-ago>
  jq -n --arg a "$1" --arg at "$(ago "$4")" \
    --arg b "**Review (x)** <!-- circle-review sha=$2 verdict=$3 -->" \
    '{author: {login: $a}, createdAt: $at, body: $b}'
}
gh() {
  case "$*" in
    "pr view "*headRefName,body*) echo "agent/issue-$3 true" ;;
    "pr view "*headRefOid,comments*)
      jq -n --argjson c "$COMMENTS" '{headRefOid: "abc1", comments: $c}' | jq -r "${@: -1}" ;;
    "api -X POST "*) echo "$*" >> "$TMP/calls"; [ "$POST_RC" = 0 ] && touch "$TMP/labeled"; return "$POST_RC" ;;
    "issue comment "*) echo "$*" >> "$TMP/calls" ;;
  esac
}
issue_has_label() { [ -f "$TMP/labeled" ]; }
change_requests() { echo 1; }
ollama_up() { return "$UP_RC"; }
ollama_paused() { return "$PAUSED_RC"; }
reset() { rm -f "$TMP/labeled"; : > "$TMP/calls"; UP_RC=1 PAUSED_RC=1 POST_RC=0; COMMENTS="[$(review bot abc1 changes 5)]"; }
untouched() { [ ! -s "$TMP/calls" ] || { echo "FAIL: $1: unexpected writes: $(cat "$TMP/calls")" >&2; fail=1; }; }
AGENT_SLOT=1  # 7 % 3

reset
check claude 7 0
grep -q 'repos/o/r/issues/7/labels -f labels\[\]=ollama-failed' "$TMP/calls" || { echo "FAIL: handoff didn't label" >&2; fail=1; }
grep -qF "$OLLAMA_FAIL_MARKER" "$TMP/calls" && { echo "FAIL: handoff counted by the breaker" >&2; fail=1; }
# Ollama returns: the label keeps the PR with Claude, with no second comment.
UP_RC=0
check ollama 7 1; check claude 7 0
[ "$(grep -c '^issue comment' "$TMP/calls")" = 1 ] || { echo "FAIL: want one handoff comment" >&2; fail=1; }

reset; UP_RC=0 PAUSED_RC=0; check claude 7 0; check ollama 7 1
reset; UP_RC=0; check claude 7 1; check ollama 7 0; untouched "ollama healthy"
reset; COMMENTS="[$(review bot abc1 changes 1)]"; check claude 7 1; untouched "brief outage"
reset; COMMENTS="[$(review bot old0 changes 5)]"; check claude 7 1; untouched "head awaiting review"
reset; COMMENTS="[$(review bot abc1 changes 9),$(review bot abc1 approve 5)]"; check claude 7 1; untouched "approved"
reset; COMMENTS="[$(review someone abc1 changes 5)]"; check claude 7 1; untouched "forged review"
reset; COMMENTS="[]"; check claude 7 1; untouched "no review"
reset; check ollama 7 0; untouched "ollama worker never hands off itself"
reset; AGENT_SLOT=0; check claude 7 1; untouched "another slot's issue"; AGENT_SLOT=1
reset; POST_RC=1; check claude 7 1
grep -q '^issue comment' "$TMP/calls" && { echo "FAIL: commented without the label" >&2; fail=1; }

[ $fail = 0 ] && echo ok
exit $fail
