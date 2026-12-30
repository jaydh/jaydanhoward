#!/usr/bin/env bash
# The human approval gate in product.sh, with a stubbed gh: a green, approved
# PR that changes a path in .github/human-review-paths is held until the
# human:approved label postdates its head commit's push; a stale approval is
# removed; the hold is announced once per commit; a PR whose files can't be
# read is held; and held PRs are not pending work (no endless re-trigger).
set -uo pipefail
ROOT=$(cd "$(dirname "$0")/.." && pwd)
cd "$ROOT"
TMP=$(mktemp -d); trap 'rm -rf "$TMP"' EXIT
export LOGDIR="$TMP/logs" GH_TOKEN=x GITHUB_REPOSITORY=o/r HOME="$TMP/home"
mkdir -p "$HOME" "$LOGDIR"
export GIT_CONFIG_GLOBAL="$TMP/gitconfig"
# shellcheck source=scripts/product.sh
. "$ROOT/scripts/product.sh"
set +e
CALLS="$TMP/calls"
SHA=abc123def456
PUSHED=2026-12-26T10:00:00Z

# FILES: the PR's changed files ("error" fails the diff); LABELED: times the
# human:approved label was added; COMMENTS: bodies of the loop's comments.
gh() {
  local filter='' a
  local -a args=("$@")
  for ((a = 0; a < ${#args[@]}; a++)); do
    [ "${args[a]}" != --jq ] || filter=${args[a+1]}
  done
  case "$1 $2" in
    "pr diff") [ "$FILES" != error ] || return 1; printf '%s\n' $FILES ;;
    "pr view")
      case " $* " in
        *headRefOid*) echo "$SHA" ;;
        *mergeable*) echo "${MERGEABLE:-MERGEABLE}" ;;
        *) jq -nc --arg b "$COMMENTS" '{comments: (if $b == "" then [] else [{author: {login: "me"}, body: $b}] end)}' | jq -r "$filter" ;;
      esac ;;
    "pr list") echo 7 ;;
    "pr comment") echo comment >> "$CALLS" ;;
    "api -X") local n=${args[3]#*/issues/}; echo "label $3 ${args[5]:-${n##*/}}" >> "$CALLS" ;;
    api\ repos/o/r/issues/*/events)
      jq -nc --arg t "$LABELED" '[($t | split(" ") | .[] | select(. != "") | {event: "labeled", label: {name: "human:approved"}, created_at: .}), {event: "labeled", label: {name: "agent"}, created_at: "2030-01-01T00:00:00Z"}]' | jq -r "$filter" ;;
    api\ repos/o/r/actions/runs*) jq -nc --arg p "$PUSHED" '{workflow_runs: [{created_at: $p}, {created_at: "2026-12-26T10:05:00Z"}]}' | jq -r "$filter" ;;
  esac
}
agent_login() { echo me; }
mine() { :; }
last_review() { echo "$SHA approve"; }
ci_state() { echo success; }

fail=0
case_() {  # case_ <name> <files> <labeled> <comments> <want held|merge> <want calls>
  FILES=$2 LABELED=$3 COMMENTS=$4; : > "$CALLS"
  local got=merge; human_hold 7 "$SHA" >/dev/null 2>&1 && got=held
  local calls; calls=$(cat "$CALLS")
  if [ "$got" = "$5" ] && [ "$calls" = "$6" ]; then echo "ok: $1"
  else echo "FAIL: $1: got $got [${calls//$'\n'/ | }], want $5 [${6//$'\n'/ | }]" >&2; fail=1; fi
}
HOLD="label POST labels[]=awaiting-human
label DELETE human:approved"

case_ "gated change without approval is held and announced" "foster-server/src/ingest.rs README.md" "" "" held "$HOLD
comment"
case_ "announced once per commit" "foster-server/migrations/0018_x.sql" "" "x <!-- circle-awaiting-human sha=$SHA -->" held "$HOLD"
case_ "a hold on an older commit is announced again" "foster-server/migrations/0018_x.sql" "" "x <!-- circle-awaiting-human sha=0ld -->" held "$HOLD
comment"
case_ "approval after the push merges" "scripts/product.sh" "2026-12-26T11:00:00Z" "" merge ""
case_ "approval before the push is stale: held, label removed" "scripts/product.sh" "2026-12-26T09:00:00Z" "" held "$HOLD
comment"
case_ "the latest approval counts" "scripts/product.sh" "2026-12-26T09:00:00Z 2026-12-26T12:00:00Z" "" merge ""
case_ "the gate's own files are gated" "scripts/product.sh" "" "" held "$HOLD
comment"
case_ "other changes merge without the human" "foster-server/src/satellites.rs widgets/life/src/lib.rs docs/GOALS.md" "" "" merge ""
case_ "unreadable diff fails closed" error "" "" held ""

# A conflicting PR goes back for a rebase before the human is asked, since the
# rebase would reset their approval; an approved one is left to trial_merge.
MERGEABLE=CONFLICTING
case_ "conflicting: rebase requested, not held for the human" "foster-server/src/ingest.rs" "" "" held "comment
label POST labels[]=changes-requested
label DELETE agent:approved
label DELETE awaiting-human"
case_ "conflicting but approved: left to the merge" "foster-server/src/ingest.rs" "2026-12-26T11:00:00Z" "" merge ""
MERGEABLE=UNKNOWN
case_ "mergeability not known yet: held as usual" "foster-server/src/ingest.rs" "" "" held "$HOLD
comment"
unset MERGEABLE

# The matcher was read when product.sh was sourced: a protected.py in the
# checkout (a PR's own, during review) that matches nothing is not used.
mkdir -p "$TMP/co/scripts" && printf 'import sys\nsys.exit(0)\n' > "$TMP/co/scripts/protected.py"
(cd "$TMP/co" && case_ "a planted protected.py is ignored" "foster-server/src/ingest.rs" "" "" held "$HOLD
comment") || fail=1

pending() {  # pending <name> <files> <labeled> <want>
  FILES=$2 LABELED=$3 COMMENTS=""
  local got; got=$(pending_work 2>/dev/null)
  if [ "$got" = "$4" ]; then echo "ok: $1"; else echo "FAIL: $1: got '$got', want '$4'" >&2; fail=1; fi
}
pending "a held PR is not pending work" "foster-server/src/ingest.rs" "" 0
pending "an approved held PR is" "foster-server/src/ingest.rs" "2026-12-26T11:00:00Z" 1
pending "an ungated green PR is" "README.md" "" 1

# review_all: a held PR is skipped, so the next approved one still merges
# (otherwise the oldest held PR takes every run's one merge attempt).
gh() { case "$1 $2" in "pr list") printf '7\n8\n' ;; "pr view") echo "$SHA" ;; esac; }
human_hold() { [ "$1" = 7 ]; }
maybe_merge() { echo "merge $1" >> "$CALLS"; }
: > "$CALLS"; review_all >/dev/null 2>&1
if [ "$(cat "$CALLS")" = "merge 8" ]; then echo "ok: review_all skips a held PR and merges the next"
else echo "FAIL: review_all: got [$(cat "$CALLS")], want [merge 8]" >&2; fail=1; fi

exit $fail
