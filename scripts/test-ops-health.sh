#!/usr/bin/env bash
# Tests scripts/ops-health.sh: fresh runs are healthy, old/missing ones stall.
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
fail() { echo "FAIL: $1" >&2; exit 1; }
runs='[{"workflowName":"Agent","status":"completed","createdAt":"2026-01-01T11:50:00Z"},
       {"workflowName":"Product","status":"queued","createdAt":"2026-01-01T11:55:00Z"},
       {"workflowName":"Product","status":"waiting","createdAt":"2026-01-01T11:40:00Z"}]'
out=$("$here/ops-health.sh" 30 2026-01-01T12:00:00Z <<<"$runs")
grep -q 'last Agent run at 2026-01-01T11:50:00Z (10 min ago), 0 queued' <<<"$out" || fail "agent line: $out"
grep -q 'last Product run at 2026-01-01T11:55:00Z (5 min ago), 2 queued' <<<"$out" || fail "product line: $out"
grep -q STALL <<<"$out" && fail "unexpected stall: $out"
out=$("$here/ops-health.sh" 30 2026-01-01T13:00:00Z <<<"$runs")
grep -q 'STALL: no Agent run for 70 min' <<<"$out" || fail "expected agent stall: $out"
grep -q 'STALL: no Product' <<<"$out" && fail "stall despite queued runs: $out"
# A long-running job creates no new runs: old createdAt + in_progress is healthy.
out=$("$here/ops-health.sh" 30 2026-01-01T12:00:00Z <<<'[{"workflowName":"Agent","status":"in_progress","databaseId":1,"createdAt":"2026-01-01T09:00:00Z"},{"workflowName":"Agent","status":"completed","createdAt":"2026-01-01T10:00:00Z"},{"workflowName":"Product","status":"completed","createdAt":"2026-01-01T10:00:00Z"}]')
grep -q 'last Agent run at .*, 0 queued/waiting, 1 in progress' <<<"$out" || fail "in progress not shown: $out"
grep -q 'STALL: no Agent' <<<"$out" && fail "stall despite in-progress run: $out"
grep -q 'STALL: no Product' <<<"$out" || fail "idle product not stalled: $out"
grep -q LONGRUN <<<"$out" && fail "180 min run flagged as long: $out"
# A much older in-progress run is warned about, without STALL; the oldest wins.
long='[{"workflowName":"Agent","status":"in_progress","databaseId":7,"createdAt":"2026-01-01T07:00:00Z"},
       {"workflowName":"Agent","status":"in_progress","databaseId":8,"createdAt":"2026-01-01T11:00:00Z"},
       {"workflowName":"Product","status":"in_progress","databaseId":9,"createdAt":"2026-01-01T01:00:00Z","startedAt":"2026-01-01T11:30:00Z"}]'
out=$("$here/ops-health.sh" 30 2026-01-01T12:00:00Z <<<"$long")
grep -q 'LONGRUN: oldest in-progress Agent run 7 has run 300 min (> 240)' <<<"$out" || fail "long run not flagged: $out"
[ "$(grep -c LONGRUN <<<"$out")" = 1 ] || fail "re-run or newer run flagged: $out"
grep -q STALL <<<"$out" && fail "long run stalled: $out"
out=$("$here/ops-health.sh" 30 2026-01-01T12:00:00Z 360 <<<"$long")
grep -q LONGRUN <<<"$out" && fail "threshold ignored: $out"
out=$("$here/ops-health.sh" 30 2026-01-01T12:00:00Z <<<'[]')
[ "$(grep -c 'STALL: no .* run found' <<<"$out")" = 2 ] || fail "empty history: $out"
out=$("$here/ops-health.sh" 30 2026-01-01T12:00:00Z <<<'[{"workflowName":"Agent","status":"requested","createdAt":"2026-01-01T11:50:00Z"},{"workflowName":"Product","status":"pending","createdAt":"2026-01-01T11:55:00Z"}]')
grep -q 'Agent run at .*, 1 queued' <<<"$out" || fail "requested not counted: $out"
grep -q 'Product run at .*, 0 queued' <<<"$out" || fail "pending counted: $out"
out=$("$here/ops-health.sh" 30 2026-01-01T12:00:00Z <<<'[{"workflowName":"Agent","status":"queued","createdAt":"2026-01-01T11:00:00Z"},{"workflowName":"Product","status":"queued","createdAt":"2026-01-01T11:55:00Z"}]')
grep -q 'RUNNER: oldest queued/waiting Agent run has waited 60 min' <<<"$out" || fail "stuck queued not flagged: $out"
grep -q 'RUNNER: .*Product' <<<"$out" && fail "fresh queued flagged: $out"
out=$("$here/ops-health.sh" 30 2026-01-01T12:00:00Z <<<'[{"workflowName":"CI","status":"queued","createdAt":"2026-01-01T09:00:00Z"},{"workflowName":"CI","status":"queued","createdAt":"2026-01-01T11:59:00Z"}]')
grep -q 'RUNNER: 2 CI run(s) queued/waiting, oldest 180 min' <<<"$out" || fail "starved CI not flagged: $out"
[ "$(grep -c 'CI run(s)' <<<"$out")" = 1 ] || fail "CI line not emitted exactly once: $out"
out=$("$here/ops-health.sh" 30 2026-01-01T12:00:00Z <<<'[{"workflowName":"CI","status":"queued","createdAt":"2026-01-01T09:00:00Z"},{"workflowName":"Product","status":"in_progress","databaseId":42,"createdAt":"2026-01-01T11:00:00Z"}]')
grep -q '1 run(s) in progress: Product 42 (60 min)' <<<"$out" || fail "busy runs not listed: $out"
out=$("$here/ops-health.sh" 30 2026-01-01T12:00:00Z <<<'[{"workflowName":"CI","status":"queued","createdAt":"2026-01-01T09:00:00Z"}]')
grep -q '0 run(s) in progress: none' <<<"$out" || fail "none not shown: $out"
out=$("$here/ops-health.sh" 30 2026-01-01T12:00:00Z <<<'[{"workflowName":"CI","status":"queued","createdAt":"2026-01-01T11:59:00Z"}]')
grep -q 'CI run' <<<"$out" && fail "fresh CI flagged: $out"
echo ok
