#!/usr/bin/env bash
# Grooming in product.sh counts only workable issues, with a stubbed gh: stuck
# agent:ready issues don't pause it, and a failing lookup skips it (#1097).
set -uo pipefail
ROOT=$(cd "$(dirname "$0")/.." && pwd)
cd "$ROOT"
TMP=$(mktemp -d); trap 'rm -rf "$TMP"' EXIT
export LOGDIR="$TMP/logs" GH_TOKEN=x GITHUB_REPOSITORY=o/r HOME="$TMP/home"
mkdir -p "$HOME"
export GIT_CONFIG_GLOBAL="$TMP/gitconfig"
# shellcheck source=scripts/product.sh
. scripts/product.sh
set +e
# groom removes .agent and reverts the tree: keep it out of the checkout.
cd "$TMP" || exit 1

# ISSUES: open agent:ready issues as JSON, or "error". The stub applies --limit
# and then runs the script's own --jq filter.
gh() {
  local filter='' limit=30 label='' a
  local -a args=("$@")
  for ((a = 0; a < ${#args[@]}; a++)); do
    case ${args[a]} in
      --jq) filter=${args[a+1]} ;;
      --limit) limit=${args[a+1]} ;;
      --label) label=${args[a+1]} ;;
    esac
  done
  [ "$1 $2 $label" = "issue list agent:ready" ] || return 0
  [ "$ISSUES" != error ] || return 1
  jq ".[:$limit]" <<<"$ISSUES" | jq -r "$filter"
}
git() { :; }
run_model() { echo groomed >> "$CALLS"; }
file_followups() { :; }
over_wip_cap() { return 1; }
CALLS="$TMP/calls"

# issues <count> [extra label]: agent:ready issues as a JSON array.
issues() {
  jq -nc --argjson n "$1" --arg l "${2:-}" \
    '[range($n) | {number: ., labels: ([{name: "agent:ready"}] + (if $l == "" then [] else [{name: $l}] end))}]'
}
join() { jq -nc '[inputs[]]' <<<"$*"; }

fail=0
check() {  # check <name> <issues> <groomed|""> [function]
  ISSUES=$2; : > "$CALLS"
  "${4:-groom}" >/dev/null 2>&1
  local got; got=$(cat "$CALLS")
  if [ "$got" = "$3" ]; then echo "ok: $1"; else echo "FAIL: $1: got '$got', want '$3'" >&2; fail=1; fi
}

STUCK=$(issues 20 agent:needs-help)
check "stuck issues alone groom" "$STUCK" groomed
check "in-progress and needs-human issues don't count" \
  "$(join "$(issues 8 agent:in-progress)" "$(issues 8 needs-human)")" groomed
check "7 workable groom" "$(join "$STUCK" "$(issues 7)")" groomed
check "8 workable don't" "$(join "$STUCK" "$(issues 8)")" ""
check "workable ones past 100 stuck ones are counted" "$(join "$(issues 150 agent:needs-help)" "$(issues 8)")" ""
check "a failed lookup skips grooming" error ""

# main(), outside the first ten minutes of the hour: grooms only when nothing is
# workable. A subshell, since main replaces the EXIT trap.
run_main() (
  secrets_present() { :; }
  sandbox_ready() { :; }
  ensure_labels() { :; }
  watch_main() { :; }
  requeue_stuck() { :; }
  reap_in_progress() { :; }
  review_all() { :; }
  digest() { :; }
  continue_if_needed() { :; }
  merge_unlock() { :; }
  date() { echo 30; }
  groom() { echo groomed >> "$CALLS"; }
  AGENT_SLOT=0 PRODUCT_GROOM=hourly main
)
check "hourly: nothing workable grooms" "$STUCK" groomed run_main
check "hourly: a workable issue waits" "$(join "$STUCK" "$(issues 1)")" "" run_main
check "hourly: a failed lookup waits" error "" run_main

exit $fail
