#!/usr/bin/env bash
# ollama_paused (#708): pause only when the last N attempts all failed recently.
set -uo pipefail
ROOT=$(cd "$(dirname "$0")/.." && pwd)
TMP=$(mktemp -d); trap 'rm -rf "$TMP"' EXIT
export GH_TOKEN=x GITHUB_REPOSITORY=o/r LOGDIR="$TMP/l"
# shellcheck source=scripts/lib.sh
. "$ROOT/scripts/lib.sh"
fail=0
NOW=100000
check() {  # check <want 0|1> <name> <events...>
  local want=$1 name=$2; shift 2
  printf '%s\n' "$@" > "$TMP/ev"
  ollama_paused "$TMP/ev"; local got=$?
  [ "$got" = "$want" ] || { echo "FAIL: $name: got $got want $want"; fail=1; }
}
export NOW
check 0 "3 recent failures" "99000 fail" "99100 fail" "99200 fail"
check 1 "success among last 3" "99000 fail" "99100 ok" "99200 fail"
check 1 "only 2 events" "99000 fail" "99200 fail"
check 1 "failures too old" "10000 fail" "10100 fail" "10200 fail"
check 0 "old success then 3 fails" "1000 ok" "99000 fail" "99100 fail" "99200 fail"
check 1 "no events"
# #725: failure counting must not depend on the ollama-failed label.
gh() { printf '%s\n' "$*" >> "$TMP/gh.log"; }
agent_login() { echo bot; }
: > "$TMP/gh.log"; ollama_events >/dev/null
if grep 'issue list' "$TMP/gh.log" | grep -q -- '--label'; then
  echo "FAIL: ollama_events filters issues by label"; fail=1
fi
grep 'issue list' "$TMP/gh.log" | grep -q -- '--search updated:>=20' \
  || { echo "FAIL: ollama_events does not bound scan by updated"; fail=1; }
grep -q 'issue list' "$TMP/gh.log" || { echo "FAIL: no issue list call"; fail=1; }
# #856: with no lookback date, scan without --search instead of an empty bound.
: > "$TMP/gh.log"; (date() { return 1; }; ollama_events >/dev/null)
grep -q 'issue list' "$TMP/gh.log" || { echo "FAIL: no issue list call without a date"; fail=1; }
if grep 'issue list' "$TMP/gh.log" | grep -q -- '--search'; then
  echo "FAIL: ollama_events searches with an empty date"; fail=1
fi
[ $fail = 0 ] && echo ok
exit $fail
