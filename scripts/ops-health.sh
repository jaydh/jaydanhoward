#!/usr/bin/env bash
# Pipeline health lines for the ops report. Reads a JSON array of workflow runs
# (gh run list --json workflowName,status,createdAt,startedAt,databaseId) on stdin and
# prints, per Agent/Product workflow, the last run time, the number of
# queued/waiting and in-progress runs, a STALL warning if no run was created for
# more than $1 minutes (default 30) and none is queued/waiting or in progress
# (runs are serialized, so a long run is healthy and creates no new ones), and a RUNNER warning if a run has been queued/waiting
# longer than that (no runner picking it up; STALL is not printed for it). CI is reported once, as
# its own RUNNER line, and only on starvation. A LONGRUN warning (no self-heal) if the
# oldest in-progress Agent/Product run started more than $3 minutes ago (default
# 240: an Agent job may wait out the previous one and then run, 90 min each), since
# in progress suppresses STALL. $2 overrides "now" (ISO, for tests).
set -euo pipefail
MAX=${1:-30}
NOW=${2:-$(date -u +%Y-%m-%dT%H:%M:%SZ)}
LONG=${3:-240}
jq -r --argjson max "$MAX" --argjson long "$LONG" --arg now "$NOW" '
  . as $runs | ($now | fromdate) as $n
  | (["Agent", "Product"][] as $w
  | [$runs[] | select(.workflowName == $w)] as $r
  | ([$r[] | select(.status == "queued" or .status == "waiting" or .status == "requested")] | length) as $q
  | ([$r[] | select(.status == "in_progress")] | length) as $p
  | if ($r | length) == 0 then
      "STALL: no \($w) run found in the fetched history (\($q) queued/waiting)"
    else
      ($r | map(.createdAt) | max) as $last
      | (($n - ($last | fromdate)) / 60 | floor) as $age
      | "last \($w) run at \($last) (\($age) min ago), \($q) queued/waiting, \($p) in progress"
        + (([$r[] | select(.status == "queued" or .status == "waiting" or .status == "requested")
             | (($n - (.createdAt | fromdate)) / 60 | floor)] | max) as $qa
           | if $qa != null and $qa > $max then "\nRUNNER: oldest queued/waiting \($w) run has waited \($qa) min (> \($max)); no runner is picking it up, check the runner scale set" else "" end)
        + (if $age > $max and $q == 0 and $p == 0 then "\nSTALL: no \($w) run for \($age) min (> \($max)); check runners, cron and disabled workflows" else "" end)
        # startedAt, when present, so a re-run of an old run is not flagged.
        + (([$r[] | select(.status == "in_progress")
             | {id: .databaseId, age: (($n - ((.startedAt // .createdAt) | fromdate)) / 60 | floor)}]
            | max_by(.age)) as $old
           | if $old != null and $old.age > $long then "\nLONGRUN: oldest in-progress \($w) run \($old.id) has run \($old.age) min (> \($long)); it may be wedged and hides stall detection, check its jobs" else "" end)
    end),
  # CI only runs on pushes/PRs, so idleness is normal: report starvation only.
  ([$runs[] | select(.workflowName == "CI" and (.status == "queued" or .status == "waiting" or .status == "requested"))
    | (($n - (.createdAt | fromdate)) / 60 | floor)] ) as $ci
  | ([$runs[] | select(.status == "in_progress")
      | "\(.workflowName) \(.databaseId) (\(($n - (.createdAt | fromdate)) / 60 | floor) min)"]) as $busy
  | if ($ci | length) > 0 and ($ci | max) > $max
    then "RUNNER: \($ci | length) CI run(s) queued/waiting, oldest \($ci | max) min (> \($max)); CI is starved of runners, check the scale set (#777); \($busy | length) run(s) in progress: \(if ($busy | length) == 0 then "none" else ($busy | join(", ")) end)"
    else empty end'
