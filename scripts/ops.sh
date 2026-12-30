#!/usr/bin/env bash
# Ops loop: every few hours, look at the last OPS_HOURS (6) of GitHub Actions
# and agent activity, find problems with the autonomous pipeline itself
# (stuck or looping runs, repeated failures, PRs or issues that stall, wasted
# usage) and file focused issues for the builders. It never edits code or
# merges; fixes go through the normal build → review → merge path.
set -euo pipefail
AGENT_ROLE=ops
source "$(dirname "$0")/lib.sh"
hide_tokens "$@"
source "$(dirname "$0")/job-logs.sh"

HOURS=${OPS_HOURS:-6}
MAX_NEW=${OPS_MAX_ISSUES:-3}
STALL_MIN=${OPS_STALL_MINUTES:-30}
LONG_MIN=${OPS_LONG_RUN_MINUTES:-240}
WORK=.agent/ops; mkdir -p "$WORK" "$LOGDIR"
SINCE=$(date -u -d "-$HOURS hours" +%Y-%m-%dT%H:%M:%SZ)
CI_GH() { GH_TOKEN="${CI_TOKEN:-$GH_TOKEN}" gh "$@"; }

# Self-heal: the Ops schedule still fires when Agent/Product runs stop being
# created (disabled workflows, dropped cron). For each workflow the health check
# calls STALL, re-enable it if disabled and dispatch it. Outcome goes to
# $WORK/heal.md, which the report (and so the ops issues) includes.
# Recent runs of the Agent and Product workflows only, queried per workflow so
# a flood of CI runs can't push them out of the window (false STALL). In-progress
# runs are also queried on their own: a wedged one is soon older than the 20 newest.
health_runs() {
  local f json=databaseId,workflowName,status,createdAt,startedAt
  for f in agent.yml product.yml ci.yml; do
    CI_GH run list -R "$REPO" --workflow "$f" --limit 20 --json "$json" || return 1
    CI_GH run list -R "$REPO" --workflow "$f" --status in_progress --limit 20 --json "$json" || return 1
  done | jq -s 'add | unique_by(.databaseId // .)'
}

heal() {
  local out w file state err runs
  : > "$WORK/heal.md"
  runs=$(health_runs) || return 0
  out=$("$(dirname "$0")/ops-health.sh" "$STALL_MIN" <<<"$runs") || return 0
  for w in Agent Product; do
    grep -q "^STALL: no $w run" <<<"$out" || continue
    file=$(tr 'A-Z' 'a-z' <<<"$w").yml
    # CI_GH uses CI_TOKEN (github.token; ops.yml grants actions: write), not
    # GH_TOKEN: the PAT has no Actions permission. A failed query is reported with
    # its real error, not folded into a fake state.
    if state=$(CI_GH api "repos/$REPO/actions/workflows/$file" --jq .state 2>&1); then
      if [ "$state" != active ]; then
        if err=$(CI_GH workflow enable "$file" -R "$REPO" 2>&1); then
          echo "- $file state was '$state'; enabled it" >> "$WORK/heal.md"
        else
          echo "- $file state was '$state'; enable FAILED ($err)" >> "$WORK/heal.md"
        fi
      fi
    elif grep -q 'HTTP 403' <<<"$state"; then
      # The token may not touch Actions, so enable/dispatch would fail too:
      # tell a human instead.
      echo "- skipped $file: token is not allowed to read its state: $state" >> "$WORK/heal.md"
      echo "- HUMAN ACTION NEEDED: ops cannot restart $file; the token was refused when reading the workflow state. Re-enable/run it manually (Actions tab) and fix token permissions. File an issue saying so." >> "$WORK/heal.md"
      continue
    else
      echo "- $file: could not read workflow state: $state" >> "$WORK/heal.md"
    fi
    if err=$(CI_GH workflow run "$file" -R "$REPO" 2>&1); then
      echo "- dispatched $file: ok" >> "$WORK/heal.md"
    else
      echo "- dispatched $file: FAILED ($err)" >> "$WORK/heal.md"
      echo "- HUMAN ACTION NEEDED: ops cannot restart $file; re-enable/run it manually (Actions tab) and fix token permissions. File an issue saying so." >> "$WORK/heal.md"
    fi
  done
  [ ! -s "$WORK/heal.md" ] || log "self-heal: $(tr '\n' ' ' < "$WORK/heal.md")"
}

# Deterministic fallback: when heal() could not restart a workflow it leaves a
# HUMAN ACTION NEEDED line in heal.md. File an issue for it here (not left to the
# model), with a fixed title per workflow so repeats are deduped against open
# ops issues.
file_human_issues() {
  local file title open_ops body
  [ -s "$WORK/heal.md" ] || return 0
  for file in $(sed -n 's/^- HUMAN ACTION NEEDED: ops cannot restart \([^;]*\);.*/\1/p' "$WORK/heal.md"); do
    title="ops: $file cannot be restarted automatically (human action needed)"
    open_ops=$(gh issue list -R "$REPO" --state open --label ops --json title --jq '.[].title') || {
      log "skip filing (gh issue list failed): $title"; continue
    }
    if grep -qxF "$title" <<<"$open_ops"; then
      log "skip duplicate: $title"; continue
    fi
    body="Ops found $file stalled and could not re-enable or dispatch it.

$(cat "$WORK/heal.md")

A human needs to re-enable/run it from the Actions tab and fix the token permissions (ops.yml needs actions: write).

_Filed by the ops loop (run ${GITHUB_RUN_ID:-local})._"
    gh issue create -R "$REPO" --title "$title" --body "$body" --label "agent,ops,priority,risk:high,needs-human" >/dev/null && log "filed: $title"
  done
}

# Ids of the 30 most recent Agent/Product runs that did some work, the
# candidates for the sample of 10 that logged agent lines. Skipped and
# replaced (cancelled while pending) runs have no logs and far outnumber real
# ones, so they must not fill the sample. A cancelled run counts only if a job
# got as far as running steps (or if that can't be checked, so the error shows).
sample_runs() {
  local id conclusion ran n=0
  while read -r id conclusion; do
    if [ "$conclusion" = cancelled ]; then
      if ran=$(CI_GH run view "$id" -R "$REPO" --json jobs \
          --jq '[.jobs[] | select((.steps | length) > 0 and .conclusion != "skipped")] | length' </dev/null); then
        [ "$ran" != 0 ] || continue
      fi
    fi
    echo "$id"
    n=$((n + 1))
    [ "$n" -lt 30 ] || break
  done < <(CI_GH run list -R "$REPO" --limit 400 --created ">=$SINCE" --status completed \
    --json databaseId,workflowName,conclusion \
    --jq '.[] | select((.workflowName == "Agent" or .workflowName == "Product")
            and (.conclusion | IN("success", "failure", "timed_out", "cancelled")))
          | "\(.databaseId) \(.conclusion)"')
}

# Filters for run_log.
failed_tail() { sed 's/^[^Z]*Z //' | grep -vE 'hook/index|DeprecationWarning|^\s*$' | tail -30; }
# Whether run_log output is worth a place in the sample: it has agent lines, or a
# fetch failed. A per-job 404 only means that job has no log.
useful_log() {
  grep -E '^\[(builder|product|ops)|fetch failed' <<<"$1" | grep -qvE '^\(job .*HTTP 404'
}

# A whole job log ends in post-job cleanup, which would crowd out the failure.
job_tail() { sed '/Post job cleanup\./,$d' | failed_tail; }
agent_lines() { grep -oE '\[(builder|product|ops)[^]]*\].*' | tail -25; }

# run_log <id> <--log|--log-failed> <filter>: the filtered log of a run. A fetch
# error is printed rather than hidden. When there is nothing to show, it falls
# back to per-job logs and annotations (job_logs: the failed jobs for
# --log-failed, every job that ran for --log), and the names of the jobs and steps
# that did not succeed are printed.
run_log() {
  local id=$1 raw out rc=0
  raw=$(CI_GH run view "$id" -R "$REPO" "$2" 2>"$WORK/gh.err") || rc=$?
  out=$("$3" <<<"$raw") || true
  [ -z "$out" ] || printf '%s\n' "$out"
  [ "$rc" -eq 0 ] || echo "(log fetch failed, exit $rc: $(head -c 500 "$WORK/gh.err"))"
  [ -z "$out" ] || return 0
  if [ "$2" = --log-failed ]; then
    out=$(job_logs "$id" job_tail) || true
  else
    out=$(job_logs "$id" "$3" '(.steps | length) > 0 and .conclusion != "skipped"') || true
  fi
  [ -z "$out" ] || printf '%s\n' "$out"
  if [ "$rc" -eq 0 ] && [ -z "$out" ]; then
    echo "(no matching log lines)"
  fi
  CI_GH run view "$id" -R "$REPO" --json jobs \
    --jq 'def bad: IN("failure", "timed_out", "cancelled");
          .jobs[] | select(.conclusion | bad)
          | "job \(.name): \(.conclusion); steps: "
            + ([.steps[] | select(.conclusion | bad) | "\(.name) (\(.conclusion))"] | join(", "))' 2>&1 || true
}

collect() {
  local f=$WORK/report.md id
  {
    echo "# Pipeline activity since $SINCE (now $(date -u +%FT%TZ))"
    echo; echo "## Pipeline health (last Agent/Product run, queued/waiting runs; STALL = no run for >${STALL_MIN}min and none queued or in progress)"
    { health_runs || echo '[]'; } \
      | "$(dirname "$0")/ops-health.sh" "$STALL_MIN" "" "$LONG_MIN"
    if [ -s "$WORK/heal.md" ]; then
      echo; echo "## Self-heal actions just taken by ops.sh (report whether they worked)"; cat "$WORK/heal.md"
    fi
    echo; echo "## Queued or waiting runs (created, workflow, status, id)"
    local st
    for st in queued waiting requested; do
      CI_GH run list -R "$REPO" --status "$st" --json databaseId,workflowName,status,createdAt \
        --jq '.[] | [.createdAt[5:16], .workflowName, .status, .databaseId] | @tsv' || true
    done
    echo; echo "## Workflow runs (created, workflow, event, branch, status, conclusion, minutes, id)"
    CI_GH run list -R "$REPO" --limit 400 --created ">=$SINCE" \
      --json databaseId,workflowName,event,headBranch,status,conclusion,createdAt,updatedAt \
      --jq '.[] | [.createdAt[5:16], .workflowName, .event, .headBranch, .status, (.conclusion // "-"),
             (((.updatedAt|fromdate) - (.createdAt|fromdate)) / 60 | floor), .databaseId] | @tsv'
    echo; echo "## Counts by workflow and conclusion"
    CI_GH run list -R "$REPO" --limit 400 --created ">=$SINCE" --json workflowName,conclusion,status \
      --jq 'group_by(.workflowName)[] | "\(.[0].workflowName): " + ([group_by(.conclusion // .status)[] | "\(.[0].conclusion // .[0].status)=\(length)"] | join(" "))'
    echo; echo "## Failed runs: log tails (most recent 8)"
    for id in $(CI_GH run list -R "$REPO" --limit 400 --created ">=$SINCE" --status failure --json databaseId --jq '.[0:8][].databaseId'); do
      echo "### run $id"; echo '```'
      run_log "$id" --log-failed failed_tail
      echo '```'
    done
    echo; echo "## Agent/product/ops log lines from runs that did work (most recent 10)"
    local out n=0 empty=
    while read -r id; do
      out=$(run_log "$id" --log agent_lines </dev/null)
      if ! useful_log "$out"; then empty+=" $id"; continue; fi
      echo "### run $id"; echo '```'
      printf '%s\n' "$out"
      echo '```'
      n=$((n + 1))
      [ "$n" -lt 10 ] || break
    done < <(sample_runs)
    [ -z "$empty" ] || echo "(passed over, no agent log lines:$empty)"
    echo; echo "## Runs in progress (started, workflow, id)"
    CI_GH run list -R "$REPO" --status in_progress --json databaseId,workflowName,createdAt \
      --jq '.[] | [.createdAt[5:16], .workflowName, .databaseId] | @tsv'
    echo; echo "## Open agent PRs (number, opened, updated, labels, reviews, title)"
    gh pr list -R "$REPO" --state open --label agent --json number,createdAt,updatedAt,labels,comments,title \
      --jq ".[] | [.number, .createdAt[5:16], .updatedAt[5:16], ([.labels[].name]|join(\",\")),
             ([$(agent_comments_jq)"'select(.body|startswith("**Review ("))] | length), .title] | @tsv'
    echo; echo "## Issues in progress or needing help (number, labels, updated, title)"
    gh issue list -R "$REPO" --state open --limit 200 --json number,labels,updatedAt,title \
      --jq '.[] | select([.labels[].name] | index("agent:in-progress") or index("agent:needs-help") or index("ollama-failed"))
             | [.number, ([.labels[].name]|join(",")), .updatedAt[5:16], .title] | @tsv'
    echo; echo "## Merged PRs in the window"
    gh pr list -R "$REPO" --state merged --limit 50 --search "merged:>=$SINCE" --json number,title,mergedAt \
      --jq '.[] | "#\(.number) \(.mergedAt[5:16]) \(.title)"'
    echo; echo "## Open ops issues (do not duplicate)"
    gh issue list -R "$REPO" --state open --label ops --json number,title --jq '.[] | "#\(.number) \(.title)"'
    echo; echo "## Ops issues closed in the last 3 days (recurrences are worth noting)"
    gh issue list -R "$REPO" --state closed --label ops --limit 30 --search "closed:>=$(date -u -d '-3 days' +%F)" \
      --json number,title --jq '.[] | "#\(.number) \(.title)"'
  } > "$f" 2>&1
  echo "$f"
}

# File the issues in .agent/ops.json. Titles and bodies are model-written, so
# hidden markers in them are defused.
file_model_issues() {
  local i n title body labels open_ops
  n=$(jq '.issues | length' .agent/ops.json)
  for ((i = 0; i < n && i < MAX_NEW; i++)); do
    title=$(jq -r ".issues[$i].title" .agent/ops.json | escape_html_comments)
    body=$(jq -r ".issues[$i].body" .agent/ops.json | escape_html_comments)$'\n\n'"_Filed by the ops loop (run ${GITHUB_RUN_ID:-local})._"
    labels="agent:ready,agent,ops"
    [ "$(jq -r ".issues[$i].priority" .agent/ops.json)" = true ] && labels+=",priority"
    if [ "$(jq -r ".issues[$i].risk_low" .agent/ops.json)" = true ]; then labels+=",risk:low"; else labels+=",risk:high"; fi
    [ "$(jq -r ".issues[$i].human" .agent/ops.json)" != true ] || labels="needs-human,agent,ops"
    open_ops=$(gh issue list -R "$REPO" --state open --label ops --json title --jq '.[].title') || {
      log "skip filing (gh issue list failed): $title"; continue
    }
    if grep -qxF "$title" <<<"$open_ops"; then
      log "skip duplicate: $title"; continue
    fi
    gh issue create -R "$REPO" --title "$title" --body "$body" --label "$labels" >/dev/null && log "filed: $title"
  done
}

main() {
  secrets_present || return 0
  sandbox_ready || return 1
  ensure_labels
  gh label create ops -R "$REPO" --color 5319e7 --description "Pipeline health (ops loop)" >/dev/null 2>&1 || true
  local report prompt logf rc=0
  heal
  # Runner-infra failures (infra-sig.sh, #734, #1114): re-run once, and report
  # them separately from test failures so a spike is visible.
  # Sourced in a subshell, not exec'd: a child exec'd with the tokens would show
  # them in its environ (#1042).
  (source "$(dirname "$0")/rerun-infra.sh") | sed 's/^/- /' >> "$WORK/heal.md" || true
  file_human_issues
  report=$(collect)
  log "report: $(wc -l < "$report") lines"
  prompt=$WORK/prompt.md; logf="$LOGDIR/ops-$(date -u +%H%M%S).log"
  cat > "$prompt" <<P
You are the ops reviewer for an autonomous development pipeline (read CLAUDE.md,
scripts/, and .github/workflows/ to understand it). Below is a report of the last
$HOURS hours of GitHub Actions and agent activity.

Find real problems with the pipeline itself, for example: runs that hang or hit
timeouts, loops that redo the same work, repeated identical failures, PRs that
sit without review/merge, issues stuck in progress or needing help, main CI red,
wasted usage (runs cancelled en masse, retries that cannot succeed), flaky tests,
runner/infra errors. A STALL line in the health section means no Agent or
Product run was created recently and none is queued or in progress (runner scale set offline, workflows disabled,
cron not firing, or a blocked concurrency group): file a priority issue.
A RUNNER line means a run has sat queued/waiting past the threshold (no runner
picks it up; self-heal will not re-dispatch while it is queued): file a priority issue,
unless an open ops issue already covers that workflow's runner problem. A RUNNER line
repeats every cycle while the run stays queued, so do not refile it. A LONGRUN
line means a run has been in progress far longer than its job timeouts should allow
(possibly wedged; nothing is re-dispatched): check its jobs and file an issue
unless an open one already covers it. For each, find the root cause in the scripts or workflows
when you can (read the code; you may run read-only commands such as gh and git).

Do NOT edit any files except .agent/ops.json. Do not file product feature work.
Skip problems already covered by an open ops issue (listed at the end). A
HUMAN ACTION NEEDED self-heal line is filed by ops.sh itself; do not file it again. Ignore
one-off cancellations caused by concurrency replacement; that is normal.

Write .agent/ops.json: {"summary": "<2-4 sentences on pipeline health>",
"issues": [{"title": "...", "body": "<evidence (run ids, PR/issue numbers, log
lines), root cause, and the concrete fix>", "priority": true|false,
"risk_low": true|false, "human": true|false}]}. human=true when the fix needs
real hardware, repo admin settings or homelab configuration (such as Helm
values): builders can't do it, so it is left for the human. Before filing, check
the open needs-help and needs-human issues below and never file the same ask
again, even reworded. At most $MAX_NEW issues, most impactful first; an
empty list is fine. priority=true only if the pipeline is blocked or main is red.

$(cat "$report")

$(stuck_issues_section)
P
  rm -f .agent/ops.json
  work_fresh || return 1
  run_model claude "$prompt" "$logf" || rc=$?
  if [ $rc -ne 0 ] && is_usage_limit "$logf"; then log "Claude usage limit reached"; return 0; fi
  work_get .agent/ops.json
  [ -f .agent/ops.json ] || { log "no ops.json (rc=$rc)"; tail -5 "$logf" >&2; return 0; }
  log "summary: $(jq -r .summary .agent/ops.json)"
  file_model_issues
}

main "$@"
