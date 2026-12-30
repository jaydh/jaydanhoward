#!/usr/bin/env bash
# Tests the run-log sections of collect() from scripts/ops.sh with a stub gh:
# runs that did no work or logged no agent lines are not sampled, per-job logs are
# used when the run log is empty, and log fetch errors are reported.
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
fail() { echo "FAIL: $1" >&2; exit 1; }
tmp=$(mktemp -d); trap 'rm -rf "$tmp"' EXIT
mkdir "$tmp/bin" "$tmp/w"
# Newest first: 20 skipped runs, a replaced (never ran) and a mid-job cancelled
# run, then a success whose log fetch fails, a failure with an empty log, a
# timeout, and enough successes to overflow the sample of 10. Among them, 300 is
# a cancelled run with no log anywhere, 301 has agent lines only in its job log.
jq -nc 'def r($id; $w; $c): {databaseId: $id, workflowName: $w, conclusion: $c, status: "completed",
    event: "schedule", headBranch: "main", createdAt: "2026-01-01T00:00:00Z", updatedAt: "2026-01-01T00:01:00Z"};
  [range(100; 120) | r(.; "Agent"; "skipped")]
  + [r(1; "Agent"; "cancelled"), r(300; "Product"; "cancelled"), r(2; "Product"; "cancelled"),
     r(301; "Product"; "cancelled"), r(3; "Agent"; "success"),
     r(4; "CI"; "failure"), r(5; "Product"; "timed_out"),
     r(200; "CI"; "failure"), r(201; "CI"; "failure"), r(202; "CI"; "failure")]
  + [range(6; 20) | r(.; "Agent"; "success")]' > "$tmp/runs.json"
cat > "$tmp/bin/gh" <<'S'
#!/usr/bin/env bash
args="$*" filter=. status=
while [ $# -gt 0 ]; do
  case "$1" in --jq) filter=$2; shift ;; --status) status=$2; shift ;; esac
  shift
done
case "$args" in
  "run list"*)
    case "$status" in
      ""|completed) cat "$STUB_RUNS" ;;
      *) jq --arg s "$status" '[.[] | select(.conclusion == $s)]' "$STUB_RUNS" ;;
    esac | jq -r "$filter" ;;
  # 200: per-job log works. 201: log fetch errors. 202: job log is empty.
  "run view 20"[012]" "*"--json jobs"*)
    id=${args#run view }; id=${id%% *}
    jq -nc --argjson id "$id" '{jobs: [{databaseId: ($id + 1000), name: "check", conclusion: "failure", steps: []},
      {databaseId: 9, name: "fine", conclusion: "success", steps: []}]}' | jq -r "$filter" ;;
  "run view 20"[012]" "*"--log-failed"*) ;;
  "api repos/r/actions/jobs/1200/logs"*)
    printf '2026-01-01T00:00:00Z test keys::roundtrip FAILED\n2026-01-01T00:00:01Z Post job cleanup.\n2026-01-01T00:00:02Z git config cleanup\n' ;;
  "api repos/r/actions/jobs/1201/logs"*) echo '{"message":"Not Found"}'; echo "HTTP 404" >&2; exit 1 ;;
  "api repos/r/actions/jobs/1202/logs"*) ;;
  "api repos/r/check-runs/120"[12]"/annotations"*)
    echo '[{"annotation_level":"failure","message":"The runner lost communication"}]' | jq -r "$filter" ;;
  "run view 30"[01]" "*"--json jobs"*)
    id=${args#run view }; id=${id%% *}
    jq -nc --argjson id "$id" '{jobs: [{databaseId: ($id + 1000), name: "product (1)", conclusion: "cancelled",
      steps: [{name: "run", conclusion: "cancelled"}]},
      {databaseId: 8, name: "never", conclusion: "cancelled", steps: []}]}' | jq -r "$filter" ;;
  "run view 30"[01]" "*"--log"*) ;;
  "api repos/r/actions/jobs/1300/logs"*) echo "HTTP 404" >&2; exit 1 ;;
  "api repos/r/actions/jobs/1301/logs"*) echo '2026-01-01T00:00:00Z [product-1] reviewing from the job log' ;;
  "api repos/r/actions/jobs/8/logs"*) echo '2026-01-01T00:00:00Z [product-9] job that never ran' ;;
  "api "*) ;;
  "run view 1 "*"--json jobs"*) echo '{"jobs":[]}' | jq -r "$filter" ;;
  "run view "*"--json jobs"*)
    echo '{"jobs":[{"name":"build","conclusion":"failure","steps":[{"name":"checkout","conclusion":"success"},{"name":"cargo test","conclusion":"failure"}]}]}' | jq -r "$filter" ;;
  "run view 3 "*"--log"*) echo "HTTP 410: log gone" >&2; exit 1 ;;
  "run view 4 "*"--log"*) ;;
  "run view "*"--log"*) id=${args#run view }; printf 'job\tstep\t2026-01-01T00:00:00Z [builder-0] working on run %s\n' "${id%% *}" ;;
  *) echo '[]' | jq -r "$filter" ;;
esac
S
chmod +x "$tmp/bin/gh"
# Extract the functions only; ops.sh runs main on source.
echo "source $here/job-logs.sh" > "$tmp/collect.sh"
for fn in health_runs sample_runs useful_log run_log collect; do
  sed -n "/^$fn() {/,/^}/p" "$here/ops.sh"
done >> "$tmp/collect.sh"
grep -E '^(failed_tail|job_tail|agent_lines)\(\)' "$here/ops.sh" >> "$tmp/collect.sh"
sed -i "s#\$(dirname \"\$0\")/ops-health.sh#$here/ops-health.sh#" "$tmp/collect.sh"
report=$(
  export PATH="$tmp/bin:$PATH" STUB_RUNS="$tmp/runs.json"
  WORK="$tmp/w" REPO=r STALL_MIN=30 HOURS=6 SINCE=2026-01-01T00:00:00Z
  CI_GH() { gh "$@"; }; agent_comments_jq() { echo '.comments[] | '; }
  source "$tmp/collect.sh"
  cat "$(collect)"
)
sampled=$(sed -n '/^## Agent\/product\/ops log lines/,/^## Runs in progress/p' <<<"$report")
ids=$(sed -n 's/^### run //p' <<<"$sampled" | tr '\n' ' ')
[ "$ids" = "2 301 3 5 6 7 8 9 10 11 " ] || fail "sampled: $ids"
grep -qF '[builder-0] working on run 2' <<<"$sampled" || fail "no log lines: $sampled"
grep -qF '[product-1] reviewing from the job log' <<<"$sampled" || fail "job log not used: $sampled"
grep -qF 'job that never ran' <<<"$sampled" && fail "read a job that never ran: $sampled"
grep -qxF '(passed over, no agent log lines: 300)' <<<"$sampled" || fail "empty run not noted: $sampled"
grep -qF '(log fetch failed, exit 1: HTTP 410: log gone)' <<<"$sampled" || fail "no fetch error: $sampled"
grep -qF 'job build: failure; steps: cargo test (failure)' <<<"$sampled" || fail "no failed step: $sampled"
failed=$(sed -n '/^## Failed runs/,/^## Agent\/product\/ops log lines/p' <<<"$report")
grep -qF '(no matching log lines)' <<<"$failed" || fail "empty log not explained: $failed"
grep -qF 'job build: failure; steps: cargo test (failure)' <<<"$failed" || fail "no failed step: $failed"
block() { sed -n "/^### run $1\$/,/^### run $2\$/p" <<<"$failed"; }
b=$(block 200 201)
grep -qx 'test keys::roundtrip FAILED' <<<"$b" || fail "per-job log not used: $b"
grep -qE 'git config cleanup|no matching log lines' <<<"$b" && fail "cleanup or empty marker shown: $b"
b=$(block 201 202)
grep -qF '(job check: log fetch failed: HTTP 404)' <<<"$b" || fail "job log error hidden: $b"
grep -qF 'failure: The runner lost communication' <<<"$b" || fail "no annotations after error: $b"
grep -qF 'Not Found' <<<"$b" && fail "error body shown as log: $b"
grep -qF 'failure: The runner lost communication' <<<"$(sed -n '/^### run 202$/,$p' <<<"$failed")" \
  || fail "no annotations for empty log: $failed"
echo ok
