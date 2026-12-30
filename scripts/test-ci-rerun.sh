#!/usr/bin/env bash
# Tests ci_rerun_once (product.sh): once-per-sha marker and rerequest failure logging.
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
fail=0
REPO=o/r; RUN="42 completed cancelled"
SHA=abcdef1234567890
COMMENTS=""; POST_RC=0
log() { echo "$*" >>"$TMP/log"; }
gh() {
  case "$1 $2" in
    "pr view") printf '%s' "$COMMENTS" ;;
    "pr comment") echo comment >>"$TMP/calls" ;;
    "api -X") echo post >>"$TMP/calls"; echo "HTTP 403: Resource not accessible" >&2; return "$POST_RC" ;;
    "api repos/"*) echo "$RUN" ;;
  esac
}
want() { [ "$2" = "$3" ] || { echo "FAIL: $1 => '$2', want '$3'" >&2; fail=1; }; }
reset() { : >"$TMP/log"; : >"$TMP/calls"; }

reset; ci_rerun_once 5 $SHA; want "success rc" $? 0
want "success posts and comments" "$(tr '\n' ' ' <"$TMP/calls")" "post comment "
want "success logs nothing" "$(cat "$TMP/log")" ""

reset; COMMENTS="x <!-- circle-ci-rerun sha=$SHA -->"; ci_rerun_once 5 $SHA; want "marker rc" $? 1
want "marker: no POST" "$(cat "$TMP/calls")" ""

reset; COMMENTS="<!-- circle-ci-rerun sha=other -->"; POST_RC=1; ci_rerun_once 5 $SHA; want "fail rc" $? 1
want "fail: no comment" "$(tr '\n' ' ' <"$TMP/calls")" "post "
grep -q "CI re-run for abcdef12 failed.*403" "$TMP/log" || { echo "FAIL: failure not logged: $(cat "$TMP/log")" >&2; fail=1; }

reset; COMMENTS=""; POST_RC=0; RUN="42 completed failure"; ci_rerun_once 5 $SHA; want "failed run rc" $? 1
want "failed run: no POST" "$(cat "$TMP/calls")" ""

[ $fail = 0 ] && echo ok
exit $fail
