#!/usr/bin/env bash
# over_my_wip in agent.sh, with a stubbed gh: a worker's open PRs count toward
# its WIP limit, except ones waiting for the human's approval (awaiting-human),
# which would otherwise leave the worker idle until the human approves them.
set -uo pipefail
ROOT=$(cd "$(dirname "$0")/.." && pwd)
cd "$ROOT"
TMP=$(mktemp -d); trap 'rm -rf "$TMP"' EXIT
export LOGDIR="$TMP/logs" GH_TOKEN=x GITHUB_REPOSITORY=o/r HOME="$TMP/home"
mkdir -p "$HOME" "$LOGDIR"
export GIT_CONFIG_GLOBAL="$TMP/gitconfig"
# shellcheck source=scripts/agent.sh
. scripts/agent.sh
set +e

# PRS: open agent PRs as JSON; the stub runs the script's own --jq filter.
gh() {
  local filter='' a
  local -a args=("$@")
  for ((a = 0; a < ${#args[@]}; a++)); do
    [ "${args[a]}" != --jq ] || filter=${args[a+1]}
  done
  [ "$1 $2" = "pr list" ] && jq -r "$filter" <<<"$PRS"
}
owns_pr() { :; }   # every listed PR is this worker's

fail=0
check() {  # check <name> <prs> <over|under>
  PRS=$2
  local got=under; over_my_wip >/dev/null 2>&1 && got=over
  if [ "$got" = "$3" ]; then echo "ok: $1"; else echo "FAIL: $1: got $got, want $3" >&2; fail=1; fi
}
check "no open PRs" '[]' under
check "an open PR fills the slot" '[{"number": 7, "labels": [{"name": "agent"}]}]' over
check "a PR waiting for the human doesn't" '[{"number": 7, "labels": [{"name": "agent"}, {"name": "awaiting-human"}]}]' under
check "a held one plus a live one does" '[{"number": 7, "labels": [{"name": "awaiting-human"}]}, {"number": 8, "labels": []}]' over
exit $fail
