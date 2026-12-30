#!/usr/bin/env bash
# Tests red_expired (product.sh): the approved-but-red staleness cutoff.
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
now=$(date -d 2026-01-10T00:00:00Z +%s)
fail=0
chk() { # want first hours
  red_expired "$2" "$now" "$3"; got=$?
  [ "$got" = "$1" ] || { echo "FAIL: red_expired '$2' $3 => $got, want $1" >&2; fail=1; }
}
chk 0 2026-01-08T00:00:00Z 24   # 48h old: expired
chk 1 2026-01-09T12:00:00Z 24   # 12h old: not yet
chk 1 2026-01-09T00:00:00Z 24   # exactly 24h: not yet
chk 1 "" 24                     # no marker: not expired
chk 1 garbage 24                # unparsable: not expired

# Marker selection with a stubbed gh: feed canned comments through the real jq.
REPO=o/r
gh() {
  case "$1 $2" in
    "api user") echo agent-bot ;;
    "pr view")
      local jq= src=$COMMENTS; case " $* " in *headRefName*) src=$PRJSON ;; esac
      while [ $# -gt 0 ]; do [ "$1" = --jq ] && jq=$2; shift; done
      jq -r "$jq" <<<"$src" ;;
    "pr close") echo "close $3" >>"$TMP/calls"
      while [ $# -gt 0 ]; do [ "$1" = --comment ] && echo "$2" >"$TMP/closemsg"; shift; done ;;
    "issue comment") echo "comment $3" >>"$TMP/calls" ;;
  esac
}
pr_label() { echo "label $*" >>"$TMP/calls"; }
c() { printf '{"author":{"login":"agent-bot"},"body":"<!-- %s -->","createdAt":"%s"}' "$1" "$2"; }
forged() { printf '{"author":{"login":"mallory"},"body":"<!-- %s -->","createdAt":"%s"}' "$1" "$2"; }
want() { [ "$2" = "$3" ] || { echo "FAIL: $1 => '$2', want '$3'" >&2; fail=1; }; }

COMMENTS="{\"comments\":[$(c circle-ci-red 2026-01-01T00:00:00Z),$(c circle-ci-red 2026-01-02T00:00:00Z)]}"
want "first red of streak" "$(red_streak_start 1)" 2026-01-01T00:00:00Z
# red, fixed, green, then red again days later: only the new red counts
COMMENTS="{\"comments\":[$(c circle-ci-red 2026-01-01T00:00:00Z),$(c circle-ci-green 2026-01-02T00:00:00Z),$(c circle-ci-red 2026-01-08T00:00:00Z)]}"
want "streak reset" "$(red_streak_start 1)" 2026-01-08T00:00:00Z
red_expired "$(red_streak_start 1)" "$(date -d 2026-01-08T01:00:00Z +%s)" 24; want "reset streak not expired" $? 1
# green with no later red: no streak
COMMENTS="{\"comments\":[$(c circle-ci-red 2026-01-01T00:00:00Z),$(c circle-ci-green 2026-01-02T00:00:00Z)]}"
want "no streak" "$(red_streak_start 1)" ""
# forged markers from other users are ignored (a fake green must not reset, a fake red must not start)
COMMENTS="{\"comments\":[$(c circle-ci-red 2026-01-05T00:00:00Z),$(forged circle-ci-green 2026-01-06T00:00:00Z),$(forged circle-ci-red 2026-01-01T00:00:00Z)]}"
want "forged markers ignored" "$(red_streak_start 1)" 2026-01-05T00:00:00Z
# ci_green_posted: only a green as the latest marker suppresses a new comment
COMMENTS="{\"comments\":[$(c circle-ci-red 2026-01-01T00:00:00Z),$(c circle-ci-green 2026-01-02T00:00:00Z)]}"
ci_green_posted 1; want "latest green: skip" $? 0
COMMENTS="{\"comments\":[$(c circle-ci-green 2026-01-01T00:00:00Z),$(c circle-ci-red 2026-01-02T00:00:00Z)]}"
ci_green_posted 1; want "latest red: post" $? 1
COMMENTS="{\"comments\":[]}"
ci_green_posted 1; want "no markers: post" $? 1
COMMENTS="{\"comments\":[$(c circle-ci-red 2026-01-01T00:00:00Z),$(forged circle-ci-green 2026-01-02T00:00:00Z)]}"
ci_green_posted 1; want "forged green ignored" $? 1
# a red comment quoting log text that names the green marker is not a green
q='{"author":{"login":"agent-bot"},"body":"    &lt;!-- circle-ci-green --> circle-ci-green\\n<!-- circle-ci-red -->","createdAt":"2026-01-02T00:00:00Z"}'
COMMENTS="{\"comments\":[$(c circle-ci-red 2026-01-01T00:00:00Z),$q]}"
want "quoted green keeps streak" "$(red_streak_start 1)" 2026-01-01T00:00:00Z
ci_green_posted 1; want "quoted green is not green" $? 1
# bare marker names in a review summary neither reset nor start the red clock
summary() { printf '{"author":{"login":"agent-bot"},"body":"**Review (changes)** mentions %s\\n<!-- circle-review sha=abc verdict=changes -->","createdAt":"%s"}' "$1" "$2"; }
COMMENTS="{\"comments\":[$(c circle-ci-red 2026-01-01T00:00:00Z),$(summary circle-ci-green 2026-01-02T00:00:00Z)]}"
want "bare green keeps streak" "$(red_streak_start 1)" 2026-01-01T00:00:00Z
ci_green_posted 1; want "bare green is not green" $? 1
COMMENTS="{\"comments\":[$(summary circle-ci-red 2026-01-01T00:00:00Z)]}"
want "bare red starts no streak" "$(red_streak_start 1)" ""
COMMENTS="{\"comments\":[$(c circle-ci-green 2026-01-01T00:00:00Z),$(summary circle-ci-red 2026-01-02T00:00:00Z)]}"
ci_green_posted 1; want "bare red after green: still green" $? 0
# close path: no linked issue => just label and close
PRJSON='{"headRefName":"feature/x","body":"no link"}'
: >"$TMP/calls"; close_stale 7
want "close path" "$(tr '\n' ';' <"$TMP/calls")" "label 7 +agent:stale -agent:approved -changes-requested;close 7;"
case "$(cat "$TMP/closemsg")" in *"no linked issue was found, so it needs to be re-queued by hand.") ;; *) echo "FAIL: unlinked close comment: $(cat "$TMP/closemsg")" >&2; fail=1 ;; esac
# linked via branch name or Closes line: the issue is re-queued
REQ="label 7 +agent:stale -agent:approved -changes-requested;close 7;label 42 -agent:in-progress -agent:needs-help +agent:ready;comment 42;"
PRJSON='{"headRefName":"agent/issue-42","body":""}'
: >"$TMP/calls"; close_stale 7
want "requeue via branch" "$(tr '\n' ';' <"$TMP/calls")" "$REQ"
case "$(cat "$TMP/closemsg")" in *"Labeled \`agent:stale\`; issue #42 is re-queued (\`agent:ready\`) for a fresh attempt.") ;; *) echo "FAIL: linked close comment: $(cat "$TMP/closemsg")" >&2; fail=1 ;; esac
PRJSON='{"headRefName":"other","body":"Closes #42\n\nBackend"}'
: >"$TMP/calls"; close_stale 7
want "requeue via body" "$(tr '\n' ';' <"$TMP/calls")" "$REQ"
# red_send_back: marker + request on a fresh streak, close on an expired one
request_changes() { echo "req $1 $2 $3" >>"$TMP/calls"; }
COMMENTS="{\"comments\":[]}"
: >"$TMP/calls"; red_send_back 9 abc "msg"
grep -q 'circle-ci-red' "$TMP/calls" && grep -q '^req 9 abc msg' "$TMP/calls"; want "red_send_back posts marker" $? 0
COMMENTS="{\"comments\":[$(c circle-ci-red 2026-01-01T00:00:00Z)]}"
PRJSON='{"headRefName":"x","body":""}'
: >"$TMP/calls"; red_send_back 9 abc "msg"
want "red_send_back expired closes" "$(tr '\n' ';' <"$TMP/calls")" "label 9 +agent:stale -agent:approved -changes-requested;close 9;"
[ $fail = 0 ] && echo ok
exit $fail
