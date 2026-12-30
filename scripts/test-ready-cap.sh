#!/usr/bin/env bash
# The ready-queue cap, with a stubbed gh: follow-ups past AGENT_READY_CAP
# workable issues are filed as agent:backlog (and fail closed when the queue
# can't be counted), and balance_queue promotes the oldest backlog issues (at
# most 5 a run) or demotes the newest non-priority workable ones.
set -uo pipefail
ROOT=$(cd "$(dirname "$0")/.." && pwd)
cd "$ROOT"
TMP=$(mktemp -d); trap 'rm -rf "$TMP"' EXIT
export LOGDIR="$TMP/logs" GH_TOKEN=x GITHUB_REPOSITORY=o/r HOME="$TMP/home"
mkdir -p "$HOME" "$LOGDIR"
export GIT_CONFIG_GLOBAL="$TMP/gitconfig"
# shellcheck source=scripts/product.sh
. "$ROOT/scripts/product.sh"   # absolute: file_followups finds followups_filter.py by it
set +e
CALLS="$TMP/calls"
AGENT_READY_CAP=3

# READY: open agent:ready issues (JSON, or "error"); BACKLOG: agent:backlog ones.
# The stub applies the script's own --jq filter; writes go to $CALLS.
gh() {
  local filter='' label='' a
  local -a args=("$@")
  for ((a = 0; a < ${#args[@]}; a++)); do
    case ${args[a]} in
      --jq) filter=${args[a+1]} ;;
      --label) label=${args[a+1]} ;;
    esac
  done
  case "$1 $2" in
    "issue list")
      case $label in
        agent:ready) [ "$READY" != error ] || return 1; jq -r "$filter" <<<"$READY" ;;
        agent:backlog) jq -r "$filter" <<<"$BACKLOG" ;;
        *) : ;;
      esac ;;
    "pr list") : ;;
    "issue create")
      for ((a = 0; a < ${#args[@]}; a++)); do
        [ "${args[a]}" != --label ] || echo "create ${args[a+1]}" >> "$CALLS"
      done ;;
    "api -X") local n=${args[3]#*/issues/}; echo "label $3 ${n%%/*}${args[5]:+ ${args[5]}}" >> "$CALLS" ;;
  esac
}

# issues <first> <count> [label]: agent:ready issues numbered from <first>.
issues() {
  jq -nc --argjson f "$1" --argjson n "$2" --arg l "${3:-}" \
    '[range($f; $f + $n) | {number: ., labels: ([{name: "agent:ready"}] + (if $l == "" then [] else [{name: $l}] end))}]'
}
join() { jq -nc '[inputs[]]' <<<"$*"; }

fail=0
expect() {  # expect <name> <want>
  local got; got=$(cat "$CALLS" 2>/dev/null)
  if [ "$got" = "$2" ]; then echo "ok: $1"; else echo "FAIL: $1:"$'\n'"got:  ${got//$'\n'/ | }"$'\n'"want: ${2//$'\n'/ | }" >&2; fail=1; fi
}

cd "$TMP" && mkdir -p .agent
cat > .agent/followups.md <<'F'
## Cache the friend list
Body one.
risk: low

## Retry uploads with jitter
Body two.

## Needs a person
human: yes

## Document the S3 endpoint
Body three.
F
followups() { READY=$1; BACKLOG='[]'; : > "$CALLS"; file_followups 7 >/dev/null 2>&1; }

followups "$(issues 1 2)"
expect "below the cap: fill it, then backlog" "create agent:ready,agent,risk:low
create agent:backlog,agent,risk:high
create needs-human,agent
create agent:backlog,agent,risk:high"
followups "$(join "$(issues 1 5 agent:needs-help)" "$(issues 10 1 agent:in-progress)")"
expect "stuck and in-progress issues don't count" "create agent:ready,agent,risk:low
create agent:ready,agent,risk:high
create needs-human,agent
create agent:ready,agent,risk:high"
followups error
expect "unknown count fails closed to the backlog" "create agent:backlog,agent,risk:low
create agent:backlog,agent,risk:high
create needs-human,agent
create agent:backlog,agent,risk:high"

balance() { READY=$1; BACKLOG=$2; : > "$CALLS"; balance_queue >/dev/null 2>&1; }
backlog() { jq -nc --argjson n "$1" '[range(100; 100 + $n) | {number: .}]'; }
balance "$(issues 1 1)" "$(backlog 4)"
expect "below the cap: promote the oldest backlog issues" "label DELETE 100
label POST 100 labels[]=agent:ready
label DELETE 101
label POST 101 labels[]=agent:ready"
AGENT_READY_CAP=20
balance "[]" "$(backlog 9)"
expect "at most 5 promotions a run" "$(for n in 100 101 102 103 104; do printf 'label DELETE %s\nlabel POST %s labels[]=agent:ready\n' $n $n; done)"
AGENT_READY_CAP=3
balance "$(join "$(issues 1 3)" "$(issues 4 1 priority)" "$(issues 5 2)" "$(issues 9 1 agent:in-progress)")" "[]"
expect "over the cap: demote the newest non-priority workable ones" "label POST 6 labels[]=agent:backlog
label DELETE 6
label POST 5 labels[]=agent:backlog
label DELETE 5
label POST 3 labels[]=agent:backlog
label DELETE 3"
balance "$(issues 1 3)" "$(backlog 2)"
expect "at the cap: nothing moves" ""
balance error "$(backlog 2)"
expect "unknown count: nothing moves" ""

exit $fail
