#!/usr/bin/env bash
# Tests scripts/rerun-infra.sh with a stub gh.
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
fail() { echo "FAIL: $1" >&2; exit 1; }
tmp=$(mktemp -d); trap 'rm -rf "$tmp"' EXIT
mkdir "$tmp/bin"
cat > "$tmp/bin/gh" <<'S'
#!/usr/bin/env bash
echo "$*" >> "$STUB_LOG"
case "$1 $2" in
  "run list") jq -nc '(now - 3600 | todate) as $new | (now - 7 * 3600 | todate) as $old
    | [{databaseId:1,attempt:1,updatedAt:$new},{databaseId:2,attempt:1,updatedAt:$new},
       {databaseId:5,attempt:1,updatedAt:$new},{databaseId:6,attempt:1,updatedAt:$new},
       (range(7; 18) | {databaseId:.,attempt:1,updatedAt:$new}),
       {databaseId:3,attempt:2,updatedAt:$new},{databaseId:4,attempt:1,updatedAt:$old}]' ;;
  "run view")
    # 5 and 6: --log-failed is empty with exit 0.
    case "$*" in
      "run view "[56]" "*"--json jobs"*) printf '%s0\tcheck\n' "$3"; exit 0 ;;
      "run view "[56]" "*) exit 0 ;;
      "run view 1"[67]" "*"--json jobs"*) printf '%s0\tcheck\n' "$3"; exit 0 ;;
    esac
    crash="TypeError: Converting circular structure to JSON
    --> starting at object with constructor 'ClientRequest'
##[error]Executing the custom container implementation failed."
    case "$3" in
      2) echo "real test failure" ;;
      7) echo "$crash" ;;
      8) printf '%s\n' "test result: FAILED. 1 passed; 1 failed" "$crash" ;;
      9) printf '\033[1m\033[91merror\033[0m: could not compile `x`\nexec stream lost\n' ;;
      10) printf '%s\n' "error: could not compile `x`" "$crash" ;;
      11) echo "##[error]Executing the custom container implementation failed." ;;
      12) echo "TypeError: Converting circular structure to JSON" ;;
      13) echo "command terminated with non-zero exit code: error executing command [sh], exit code 137" ;;
      14) printf '%s\n' "##[error]context deadline exceeded" "##[error]Executing the custom container implementation failed." ;;
      15) printf '%s\n' "test a ... FAILED" "##[error]Process completed with exit code 137." ;;
      16) echo "   Compiling x v0.1.0" ;;
      17) echo "test a ... FAILED" ;;
      *) echo "##[error]Container hook exited without a result (exec stream lost)" ;;
    esac ;;
  "api repos/r/actions/jobs/50/logs") echo "2026-01-01T00:00:00Z exec stream lost" ;;
  "api repos/r/actions/jobs/60/logs") exit 1 ;;
  "api repos/r/check-runs/"[61]*"0/annotations") echo "failure: exec stream lost" ;;
esac
S
chmod +x "$tmp/bin/gh"
export PATH="$tmp/bin:$PATH" STUB_LOG="$tmp/log" REPO=r GH_TOKEN=x
out=$("$here/rerun-infra.sh")
grep -q "^run rerun 1 -R r --failed" "$tmp/log" || fail "run 1 not re-run"
grep -q "^run rerun 5 -R r --failed" "$tmp/log" || fail "per-job log not used"
grep -q "^run rerun 6 -R r --failed" "$tmp/log" || fail "annotations not used"
grep -q "run rerun 2 " "$tmp/log" && fail "code failure re-run"
grep -qE "run (view|rerun) 3 " "$tmp/log" && fail "second attempt not skipped"
grep -qE "run (view|rerun) 4 " "$tmp/log" && fail "old run not skipped"
grep -q "^run rerun 7 -R r --failed" "$tmp/log" || fail "hook crash not re-run"
for i in 8 9 10; do
  grep -q "run rerun $i " "$tmp/log" && fail "code failure $i with an infra signature re-run"
done
grep -qE "run rerun (11|12) " "$tmp/log" && fail "partial crash signature re-run"
grep -q "^run rerun 13 -R r --failed" "$tmp/log" || fail "exit 137 not re-run"
grep -q "^run rerun 14 -R r --failed" "$tmp/log" || fail "hook deadline not re-run"
grep -q "run rerun 15 " "$tmp/log" && fail "failed test with exit 137 re-run"
grep -q "^run rerun 16 -R r --failed" "$tmp/log" || fail "annotations not checked for a partial log"
grep -q "run rerun 17 " "$tmp/log" && fail "failed test with an infra annotation re-run"
grep -qF "actions/jobs/160/logs" "$tmp/log" && fail "job log fetched for annotations only"
grep -qF "INFRA: 8 run(s) failed with 'exec stream lost' (1 5 6 16 1 5 6 16); re-ran 8 (1 5 6 16 1 5 6 16)" <<<"$out" || fail "report: $out"
grep -qF "INFRA: 2 run(s) failed with 'circular JSON (ClientRequest)' (7 7); re-ran 2 (7 7)" <<<"$out" || fail "report: $out"
# The call as written in ops.sh, where REPO is set (lib.sh) but not exported.
call=$(grep -E '^[^#]*/rerun-infra\.sh' "$here/ops.sh")
: > "$tmp/log"
env -u REPO bash -c "set -euo pipefail; REPO=r; WORK=\$1; $call" "$here/ops.sh" "$tmp"
grep -q "^run rerun 1 -R r --failed" "$tmp/log" || fail "ops.sh call did not re-run"
grep -q "^- INFRA: " "$tmp/heal.md" || fail "ops.sh call reported nothing"
echo ok
