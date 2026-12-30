#!/usr/bin/env bash
# Tests stale_in_progress (lib.sh): the reaper selects only issues idle past the
# cutoff, and nothing while an older Agent run is still in progress.
set -euo pipefail
ROOT=$(cd "$(dirname "$0")/.." && pwd)
cd "$ROOT"
TMP=$(mktemp -d); trap 'rm -rf "$TMP"' EXIT
export LOGDIR="$TMP/logs" GH_TOKEN=pat CI_TOKEN=ci GITHUB_REPOSITORY=o/r HOME="$TMP/home" GIT_CONFIG_GLOBAL="$TMP/gitconfig"
mkdir -p "$HOME"
# shellcheck source=scripts/lib.sh
. scripts/lib.sh
fail() { echo "FAIL: $1" >&2; exit 1; }
# Like the real tokens: only CI_TOKEN has Actions access, only the PAT has
# issues and pull-requests access.
check_token() {
  local want=$GH_PAT
  case "$*" in "run list"*) want=$CI_TOKEN ;; esac
  [ "$GH_TOKEN" = "$want" ] || { echo "HTTP 403: wrong token for $1 $2" >&2; return 1; }
}
GH_PAT=$GH_TOKEN
now=2026-01-01T12:00:00Z
issues='[{"number":1,"updatedAt":"2026-01-01T09:00:00Z"},
         {"number":2,"updatedAt":"2026-01-01T11:00:00Z"},
         {"number":3,"updatedAt":"2026-01-01T10:29:59.123Z"},
         {"number":4,"updatedAt":"2026-01-01T10:30:01Z"}]'
got=$(stale_in_progress $now 90 '[]' <<<"$issues" | tr '\n' ' ')
[ "$got" = "1 3 " ] || fail "no runs: got '$got'"
runs='[{"status":"completed","createdAt":"2026-01-01T05:00:00Z"},{"status":"in_progress","createdAt":"2026-01-01T11:30:00Z"}]'
got=$(stale_in_progress $now 90 "$runs" <<<"$issues" | tr '\n' ' ')
[ "$got" = "1 3 " ] || fail "recent run: got '$got'"
runs='[{"status":"in_progress","createdAt":"2026-01-01T10:00:00Z"}]'
got=$(stale_in_progress $now 90 "$runs" <<<"$issues")
[ -z "$got" ] || fail "old running run: got '$got'"
# A zombie in_progress run older than the 180 min cap must not block reaping.
runs='[{"status":"in_progress","createdAt":"2026-01-01T03:00:00Z"}]'
got=$(stale_in_progress $now 90 "$runs" <<<"$issues" 2>/dev/null | tr '\n' ' ')
[ "$got" = "1 3 " ] || fail "zombie run: got '$got'"
# A blocking run is logged.
runs='[{"status":"in_progress","createdAt":"2026-01-01T10:00:00Z"}]'
msg=$(stale_in_progress $now 90 "$runs" <<<"$issues" 2>&1 >/dev/null)
case "$msg" in *"not reaped"*) ;; *) fail "blocked reap not logged: '$msg'" ;; esac
# A claimed issue is blocked only by its latest claiming run, whatever its age.
export AGENT_LOGIN=bot
claim() { jq -nc --arg r "$1" --arg who "${2:-bot}" '{author:{login:$who},body:"x\n<!-- circle-claim run=\($r) -->"}'; }
issue() { local n=$1; shift; printf '{"number":%s,"updatedAt":"2026-01-01T09:00:00Z","comments":[%s]}' "$n" "$(IFS=,; echo "$*")"; }
# reap <runs> <issue-json>...: the numbers selected, space-terminated.
reap() { local r=$1; shift; stale_in_progress $now 90 "$r" <<<"[$(IFS=,; echo "$*")]" 2>/dev/null | tr '\n' ' '; }
run() { printf '{"status":"in_progress","createdAt":"2026-01-01T%s:00Z","databaseId":%s}' "$1" "$2"; }
got=$(reap "[$(run 10:00 7)]" "$(issue 1 "$(claim 6)")" "$(issue 3 "$(claim 7)")")
[ "$got" = "1 " ] || fail "claimed: got '$got'"
got=$(reap "[$(run 11:30 7)]" "$(issue 1 "$(claim 7)")")
[ -z "$got" ] || fail "recent claiming run: got '$got'"
got=$(reap "[$(run 03:00 7)]" "$(issue 1 "$(claim 7)")")
[ "$got" = "1 " ] || fail "zombie claiming run: got '$got'"
got=$(reap "[$(run 10:00 7)]" "$(issue 1 "$(claim 7)" "$(claim 6)")")
[ "$got" = "1 " ] || fail "latest claim wins: got '$got'"
got=$(reap "[$(run 10:00 7)]" "$(issue 1)" "$(issue 2 "$(claim local)")" "$(issue 3 "$(claim 6 mallory)")")
[ -z "$got" ] || fail "no usable claim must block: got '$got'"
many=$(for _ in $(seq 100); do claim 6; done | paste -sd,)
got=$(reap "[$(run 10:00 7)]" "$(issue 1 "$many")")
[ -z "$got" ] || fail "possibly truncated comments must block: got '$got'"
# claim_issue records the run id and prints the comment id.
gh() { printf '%s\n' "$*" >"$TMP/claim"; echo "https://github.com/o/r/issues/5#issuecomment-99"; }
got=$(GITHUB_RUN_ID=7 claim_issue 5)
[ "$got" = 99 ] || fail "claim id: got '$got'"
grep -q '<!-- circle-claim run=7 -->' "$TMP/claim" || fail "claim marker missing"
unset -f gh
prs='[{"headRefName":"agent/issue-1","body":""},{"headRefName":"other","body":"Closes #3."}]'
got=$(stale_in_progress $now 90 '[]' "$prs" <<<"$issues")
[ -z "$got" ] || fail "open PRs: got '$got'"
prs='[{"headRefName":"agent/issue-1","body":""},{"headRefName":"x","body":"Closes #30"}]'
got=$(stale_in_progress $now 90 '[]' "$prs" <<<"$issues" | tr '\n' ' ')
[ "$got" = "3 " ] || fail "partial PRs: got '$got'"
# Fail closed when the open-PR list is a full page.
CALLS="$TMP/calls"; : >"$CALLS"
PRN=200
gh() {
  check_token "$@" || return 1
  case "$*" in
    "run list"*) echo '[]' ;;
    "pr list"*) jq -nc --argjson n "$PRN" '[range($n) | {headRefName:"x",body:""}]' ;;
    "issue list"*) echo '[{"number":1,"updatedAt":"2026-01-01T09:00:00Z"}]' ;;
    "api"*) echo "$*" >>"$CALLS" ;;
  esac
}
reap_in_progress
[ ! -s "$CALLS" ] || fail "reaped despite full PR page"
PRN=199
reap_in_progress
[ -s "$CALLS" ] || fail "did not reap below the PR limit"
# Without CI_TOKEN the run list falls back to GH_TOKEN.
: >"$CALLS"
msg=$(unset CI_TOKEN; check_token() { [ "$GH_TOKEN" = "$GH_PAT" ]; }; reap_in_progress 2>&1)
[ -s "$CALLS" ] || fail "no CI_TOKEN: did not reap: '$msg'"
# stderr warnings from a successful gh must not corrupt the JSON (#821).
: >"$CALLS"
gh() {
  check_token "$@" || return 1
  case "$*" in
    "run list"*) echo "warning: run" >&2; echo '[]' ;;
    "pr list"*) echo "warning: pr" >&2; echo '[]' ;;
    "issue list"*) echo '[{"number":1,"updatedAt":"2026-01-01T09:00:00Z"}]' ;;
    "api"*) echo "$*" >>"$CALLS" ;;
  esac
}
reap_in_progress
[ -s "$CALLS" ] || fail "stderr warning on success stopped reaping"
# On failure, gh's stderr is logged and nothing is reaped.
for failing in run pr; do
  : >"$CALLS"
  gh() {
    check_token "$@" || return 1
    case "$*" in
      "$failing list"*) echo "boom from $failing" >&2; return 1 ;;
      "run list"*|"pr list"*) echo '[]' ;;
      "issue list"*) echo '[{"number":1,"updatedAt":"2026-01-01T09:00:00Z"}]' ;;
      "api"*) echo "$*" >>"$CALLS" ;;
    esac
  }
  msg=$(reap_in_progress 2>&1)
  case "$msg" in *"boom from $failing"*) ;; *) fail "$failing list error not logged: '$msg'" ;; esac
  [ ! -s "$CALLS" ] || fail "reaped despite failed $failing list"
done
unset -f gh
grep -q "^  reap_in_progress || true" scripts/product.sh || fail "product.sh main must call reap_in_progress"
! grep -q "^  push:" .github/workflows/agent.yml || fail "agent.yml must not trigger on push (#807, #800)"
grep -q "timeout-minutes: 90" .github/workflows/agent.yml || fail "agent.yml timeout-minutes must stay tight (90)"
echo ok
