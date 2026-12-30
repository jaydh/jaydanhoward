#!/usr/bin/env bash
# Dry run of step() in agent.sh with BACKEND=ollama (#642), everything outside
# it stubbed: a pending revision runs before the WIP checks, and a failed one
# hands the PR to Claude by labeling the issue ollama-failed.
set -uo pipefail
ROOT=$(cd "$(dirname "$0")/.." && pwd)
cd "$ROOT"
TMP=$(mktemp -d); trap 'rm -rf "$TMP"' EXIT
export LOGDIR="$TMP/logs" GH_TOKEN=x GITHUB_REPOSITORY=o/r GITHUB_RUN_ID=77 HOME="$TMP/home"
mkdir -p "$HOME"
export GIT_CONFIG_GLOBAL="$TMP/gitconfig"
# shellcheck source=scripts/agent.sh
. scripts/agent.sh
set +e
BACKEND=ollama

# Stubs record to $TMP/calls (a file, so calls from $(...) are seen too).
called() { echo "$*" >> "$TMP/calls"; }
ollama_up() { called ollama_up; }
ollama_paused() { called ollama_paused; return 1; }
next_revision() { called next_revision; echo "$PENDING"; }
revise() { called "revise $*"; return "$REVISE_RC"; }
over_wip_cap() { called over_wip_cap; return "$CAP_RC"; }
over_my_wip() { called over_my_wip; return "$WIP_RC"; }
next_issue() { called "next_issue $*"; echo 8; }
work_on() { called "work_on $* label=${GIVE_UP_LABEL:-}"; }
gh() {
  called "gh $*"
  [ "$1 $2" = "pr view" ] && echo agent/issue-6
  return "$GH_RC"
}
git() { called "git $*"; }

fail=0
# run <name> <want rc> <want calls, one per line>: one step, compare rc and trace.
run() {
  local rc=0
  : > "$TMP/calls"; REVISED=" "
  step || rc=$?
  [ "$rc" = "$2" ] || { echo "FAIL: $1: step = $rc, want $2" >&2; fail=1; }
  diff <(printf '%s\n' "$3") "$TMP/calls" >&2 || { echo "FAIL: $1: calls differ (< want, > got)" >&2; fail=1; }
}
PENDING=6 REVISE_RC=0 CAP_RC=0 WIP_RC=0 GH_RC=0

head=$'ollama_up\nollama_paused\nnext_revision'
# The WIP checks would both say stop; the revision still runs, and they're never asked.
run "revision at the WIP cap" 0 "$head"$'\nrevise 6 ollama'
[ "$REVISED" = " 6 " ] || { echo "FAIL: REVISED='$REVISED', want ' 6 '" >&2; fail=1; }

handoff="$head
revise 6 ollama
gh pr view 6 -R o/r --json headRefName --jq .headRefName
gh issue comment 6 -R o/r --body Agent run 77: Ollama revision of PR #6 failed; handing to Claude.
$OLLAMA_FAIL_MARKER
gh api -X POST repos/o/r/issues/6/labels -f labels[]=ollama-failed
git checkout -q main"
REVISE_RC=1
run "failed revision" 0 "$handoff"
# A failing comment must not stop the label (nor the label the checkout).
GH_RC=1
run "failed revision, gh failing" 0 "$handoff"
REVISE_RC=0 GH_RC=0

# With nothing to revise, the WIP checks gate new work.
PENDING=
run "over the global cap" 1 "$head"$'\nover_wip_cap'
CAP_RC=1
run "over my WIP" 1 "$head"$'\nover_wip_cap\nover_my_wip'
WIP_RC=1
run "new issue" 0 "$head"$'\nover_wip_cap\nover_my_wip\nnext_issue ollama\nwork_on 8 ollama label=ollama-failed'

[ $fail = 0 ] && echo ok
exit $fail
