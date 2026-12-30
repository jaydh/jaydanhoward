#!/usr/bin/env bash
# Builder loop: revise PRs the reviewer sent back, then implement ready issues.
# See CLAUDE.md "Autonomous workflow"; the product/review loop is scripts/product.sh.
#
# env:
#   GH_TOKEN                 PAT for jaydh/jaydanhoward (issues, PRs, contents). Never passed to the model.
#   CLAUDE_CODE_OAUTH_TOKEN  from `claude setup-token`
#   OLLAMA_URL, OLLAMA_MODEL fallback backend (Anthropic-compatible /v1/messages)
#   AGENT_BACKEND            auto (default) | claude | ollama
#   AGENT_ISSUE              optional issue number to work on
#   AGENT_MAX_ISSUES         max work items per run (default 20)
#   AGENT_MAX_MINUTES        stop starting new work after this long (default 60), so
#                            the next run picks up script changes
#   AGENT_MAX_REVISIONS      change requests before a PR goes to a human (default 3)
#   AGENT_MAX_OPEN_PRS       don't start new issues at or above this many open
#                            agent PRs; revisions still run (default 15)
set -euo pipefail
AGENT_ROLE=${AGENT_ROLE:-builder}
# shellcheck source=scripts/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
[ "${BASH_SOURCE[0]}" != "$0" ] || hide_tokens "$@"

WORKING_ISSUE=
# release_issue: on exit, drop agent:in-progress from an issue work_on was
# still holding. Success and give-up paths clear WORKING_ISSUE or the label.
release_issue() {
  [ -n "$WORKING_ISSUE" ] || return 0
  local n=$WORKING_ISSUE; WORKING_ISSUE=
  gh api -X DELETE "repos/$REPO/issues/$n/labels/agent:in-progress" >/dev/null 2>&1 || true
}

# work_on: run work_on_inner with a trap, so a cancelled or timed-out run
# (killed before any normal path clears the label) doesn't leave the issue
# agent:in-progress, hidden from next_issue forever. Every normal return has
# already settled the labels, so WORKING_ISSUE is cleared once it returns.
work_on() {
  local rc=0
  WORKING_ISSUE=$1
  trap 'exit 143' TERM
  trap 'exit 130' INT
  work_on_inner "$@" || rc=$?
  WORKING_ISSUE=
  return $rc
}

work_on_inner() {
  local issue=$1 backend=$2
  local branch="agent/issue-$issue"
  log "issue #$issue with $backend"
  # Claim before labeling, so the label never sits beside an older run's claim.
  local claim
  claim=$(claim_issue "$issue") || { claim=; log "could not record the claim on #$issue"; }
  gh issue edit "$issue" -R "$REPO" --add-label agent:in-progress >/dev/null
  git checkout -q main && git pull -q --ff-only
  rm -rf .agent && mkdir -p .agent
  work_checkout "$branch" main || [ -z "$SANDBOX_USER" ] \
    || { give_up "$issue" "could not set up the sandbox checkout"; return 0; }

  local prompt="$LOGDIR/prompt-$issue.md"
  {
    echo "You are the autonomous developer for jaydanhoward.com (this repo). Follow CLAUDE.md exactly and read docs/GOALS.md."
    echo "Implement GitHub issue #$issue, then run the required checks until they pass and commit."
    echo
    gh issue view "$issue" -R "$REPO" --json title,body,comments \
      --jq '"# " + .title + "\n\n" + .body + "\n\n" + (['"$(agent_comments_jq)"'select(.body | contains("<!-- circle-claim ") | not) | "---\n" + .author.login + ": " + .body] | join("\n"))'
    echo
    stuck_issues_section
  } > "$prompt"

  local logf="$LOGDIR/run-$issue-$backend.log" rc=0
  run_model "$backend" "$prompt" "$logf" || rc=$?
  if [ $rc -ne 0 ] && [ "$backend" = claude ] && is_usage_limit "$logf"; then
    log "Claude usage limit reached"
    gh issue edit "$issue" -R "$REPO" --remove-label agent:in-progress >/dev/null
    # Retried every few minutes until the limit resets: don't pile up claims.
    [ -z "$claim" ] || gh api -X DELETE "repos/$REPO/issues/comments/$claim" >/dev/null 2>&1 || true
    git checkout -q main
    return 75
  fi

  if [ $rc -ne 0 ] && [ -z "$(work git status --porcelain)" ] && [ -z "$(work git rev-list main..HEAD)" ]; then
    give_up "$issue" "$backend exited with status $rc$([ "$rc" = 124 ] && echo ' (timed out)') before changing anything" "$logf"; return 0
  fi

  work_get .agent/blocked.md
  if [ -f .agent/blocked.md ]; then
    gh issue comment "$issue" -R "$REPO" --body "Agent needs input:"$'\n\n'"$(escape_html_comments < .agent/blocked.md)" >/dev/null
    gh issue edit "$issue" -R "$REPO" --remove-label agent:in-progress --add-label agent:needs-help >/dev/null
    git checkout -q main; return 0
  fi

  # One repair round if the checks fail.
  if ! checks > "$LOGDIR/checks-$issue.log" 2>&1; then
    printf 'The required checks fail. Fix them, then commit.\n\n```\n%s\n```\n' "$(tail -c 8000 "$LOGDIR/checks-$issue.log")" > "$prompt.fix"
    run_model "$backend" "$prompt.fix" "$logf.fix" || true
    checks > "$LOGDIR/checks-$issue.log" 2>&1 || { give_up "$issue" "checks still failing" "$LOGDIR/checks-$issue.log"; return 0; }
  fi

  work_get .agent/followups.md
  file_followups "$issue"
  rm -rf .agent
  work_fn drop_lock_noise main
  { work git add -A && work git commit -q -m "Agent: finish #$issue" 2>/dev/null; } || true
  if [ -z "$(work git rev-list main..HEAD)" ]; then give_up "$issue" "no changes produced" "$logf"; return 0; fi
  work_publish "$branch" || { give_up "$issue" "could not import the commits from the sandbox"; return 0; }

  git push -q -f origin "$branch"
  local labels="agent"
  [ "$backend" = ollama ] && labels+=",risk:low"
  if ! gh pr view "$branch" -R "$REPO" >/dev/null 2>&1; then
    gh pr create -R "$REPO" --head "$branch" --base main --label "$labels" \
      --title "$(gh issue view "$issue" -R "$REPO" --json title --jq .title)" \
      --body "Closes #$issue"$'\n\n'"Backend: $backend. Run: ${GITHUB_SERVER_URL:-}/${REPO}/actions/runs/${GITHUB_RUN_ID:-local}" >/dev/null
  fi
  git checkout -q main
}

# next_revision: oldest open agent PR the reviewer sent back.
REVISED=" "   # PRs already revised in this run
next_revision() {
  local pr
  for pr in $(gh pr list -R "$REPO" --state open --label changes-requested --label agent --json number \
      --jq 'sort_by(.number) | .[].number'); do
    owns_pr "$pr" || continue
    case "$REVISED" in *" $pr "*) continue ;; esac
    # Only revise what the latest review covers; a newer head is awaiting review.
    local head last
    head=$(gh pr view "$pr" -R "$REPO" --json headRefOid --jq .headRefOid)
    last=$(last_review "$pr")
    [ "${last%% *}" = "$head" ] || continue
    echo "$pr"; return 0
  done
}

# revise <pr> <backend>: address the latest review on the PR's branch.
# Returns 75 on a Claude usage limit, and 1 when the Ollama backend couldn't
# produce a revision (conflicts left, checks still failing, or neither a commit
# nor a reply): step() then hands the PR to Claude, so nothing is pushed and the
# change request stays pending. Failures that aren't the model's doing (fetch,
# push) return 0 and are retried by the next run.
revise() {
  local pr=$1 backend=$2 branch rc=0
  branch=$(gh pr view "$pr" -R "$REPO" --json headRefName --jq .headRefName)
  if [ "$(change_requests "$pr")" -gt "${AGENT_MAX_REVISIONS:-3}" ]; then
    # Builder and reviewer can't converge: close it and start the issue over,
    # carrying the review history. A second failure asks the human for help.
    local issue
    issue=$(gh pr view "$pr" -R "$REPO" --json body --jq .body | grep -oiE 'closes #[0-9]+' | grep -oE '[0-9]+' | head -1 || true)
    log "PR #$pr: no convergence after ${AGENT_MAX_REVISIONS:-3} rounds; restarting #${issue:-?}"
    gh pr close "$pr" -R "$REPO" --delete-branch --comment "Closing: builder and reviewer didn't converge. Restarting the issue from scratch with this history." >/dev/null
    if [ -n "$issue" ]; then
      local prior
      prior=$(gh issue view "$issue" -R "$REPO" --json comments --jq "$(agent_comments_jq)"'.body') || prior=
      if grep -q "Restarted after PR" <<<"$prior"; then
        gh issue edit "$issue" -R "$REPO" --remove-label agent:in-progress --add-label agent:needs-help >/dev/null
        gh issue comment "$issue" -R "$REPO" --body "Second attempt also failed review (PR #$pr); needs a decision." >/dev/null
      else
        gh issue comment "$issue" -R "$REPO" --body "Restarted after PR #$pr failed review ${AGENT_MAX_REVISIONS:-3} times. Read that PR's review comments before starting." >/dev/null
        gh issue edit "$issue" -R "$REPO" --remove-label agent:in-progress >/dev/null
      fi
    fi
    return 0
  fi
  log "revising PR #$pr ($branch) with $backend"
  if ! { [ -n "$branch" ] && git fetch -q origin "$branch" && work_checkout "$branch" "origin/$branch"; }; then
    log "PR #$pr: could not check out its branch; leaving it for the next run"
    git checkout -q main; return 0
  fi
  # Bring in main; leave any conflicts in the tree for the model to resolve.
  local conflicts=""
  if ! work git merge -q --no-edit origin/main >/dev/null 2>&1; then
    conflicts=$(work git diff --name-only --diff-filter=U | tr '\n' ' ')
  fi
  # What the model starts from: a HEAD still here afterwards means no commit.
  local start; start=$(work git rev-parse HEAD)
  rm -rf .agent && mkdir -p .agent
  local prompt="$LOGDIR/prompt-pr$pr.md" logf="$LOGDIR/revise-$pr-$backend.log"
  {
    echo "You are the autonomous developer for jaydanhoward.com (this repo). Follow CLAUDE.md exactly and read docs/GOALS.md."
    echo "The reviewer requested changes on PR #$pr (branch $branch). Address every point,"
    echo "run the required checks until they pass, and commit. If you disagree with a point,"
    echo "explain why in .agent/reply.md instead of changing the code."
    if [ -n "$conflicts" ]; then
      echo "origin/main has been merged into this branch with conflicts in: $conflicts"
      echo "Resolve them (keep main's changes; e.g. renumber this branch's migrations after main's), then commit the merge."
    fi
    echo
    gh pr view "$pr" -R "$REPO" --json title,body --jq '"# " + .title + "\n\n" + .body'
    echo; echo "## Review"
    gh pr view "$pr" -R "$REPO" --json comments --jq "[$(agent_comments_jq)"'.body | select(test("<!-- circle-review sha=[0-9a-f]+ verdict=[a-z]+ -->"))] | last'
  } > "$prompt"
  run_model "$backend" "$prompt" "$logf" || rc=$?
  if [ $rc -ne 0 ] && [ "$backend" = claude ] && is_usage_limit "$logf"; then
    git checkout -q -- . ; git checkout -q main; return 75
  fi
  if ! checks > "$LOGDIR/checks-pr$pr.log" 2>&1; then
    printf 'The required checks fail. Fix them, then commit.\n\n```\n%s\n```\n' "$(tail -c 8000 "$LOGDIR/checks-pr$pr.log")" > "$prompt.fix"
    run_model "$backend" "$prompt.fix" "$logf.fix" || true
    # Claude's push goes to CI and review regardless; Ollama's must pass first.
    if [ "$backend" = ollama ] && ! checks > "$LOGDIR/checks-pr$pr.log" 2>&1; then
      log "PR #$pr: checks still failing; not pushing"
      drop_revision "$branch"; return 1
    fi
  fi
  local reply=""
  # Strip HTML comments so a reply can never carry a review marker.
  work_get .agent/reply.md
  [ -f .agent/reply.md ] && reply=$(escape_html_comments < .agent/reply.md)
  rm -rf .agent
  if [ -n "$(work git diff --name-only --diff-filter=U)" ] || work git grep -qE '^(<<<<<<<|>>>>>>>) ' -- ':!*.md'; then
    log "PR #$pr: unresolved conflicts remain; not pushing"
    drop_revision "$branch"
    [ "$backend" != ollama ] || return 1
    return 0
  fi
  work_fn drop_lock_noise origin/main
  { work git add -A && work git commit -q -m "Agent: address review on #$pr" 2>/dev/null; } || true
  # A clean merge of main alone doesn't address the review.
  if [ "$backend" = ollama ] && [ -z "$reply" ] && [ "$(work git rev-parse HEAD)" = "$start" ]; then
    log "PR #$pr: no commit and no reply (model exit $rc); not pushing"
    drop_revision "$branch"; return 1
  fi
  # Drop the old approval before new commits land, so nothing merges unreviewed.
  # agent/* branches belong to the builder, so a rebase may rewrite them;
  # --force-with-lease still refuses if someone else pushed meanwhile.
  if ! { work_publish "$branch" && git push -q --force-with-lease="$branch:origin/$branch" origin "$branch"; }; then
    log "PR #$pr: push failed; leaving it for the next run"
    git checkout -q main; return 0
  fi
  # Clear labels only after the push, so the reviewer never sees an unlabeled
  # PR whose head is still the commit it asked to change.
  pr_label "$pr" -agent:approved -changes-requested
  [ -n "$reply" ] && gh pr comment "$pr" -R "$REPO" --body "Builder reply:"$'\n\n'"$reply" >/dev/null
  git checkout -q main
}

# drop_revision <branch>: discard an unpushed revision, including a merge in
# progress, and go back to main.
drop_revision() {
  # The sandbox's clone is simply replaced next time; ours is still on main.
  [ -n "$SANDBOX_USER" ] || git reset -q --hard "origin/$1"
  git checkout -q main
}

# One unit of work. Returns 0 if it did something, 1 if nothing is ready, 2 to stop.
# A worker owns the PRs for its issues: Claude slot k the agent/issue-N
# branches with N % 3 == k (not built by Ollama), the Ollama worker the ones
# it built.
owns_pr() {  # owns_pr <pr>
  local info n ollama
  info=$(gh pr view "$1" -R "$REPO" --json headRefName,body --jq '"\(.headRefName) \(.body | test("Backend: ollama"))"') || return 1
  n=${info%% *}; n=${n#agent/issue-}
  case "$n" in ''|*[!0-9]*) return 1 ;; esac
  ollama=${info##* }
  # An Ollama-built PR goes to a Claude slot once Ollama gave up on it.
  if [ "$ollama" = true ] && ollama_handed_off "$1" "$n"; then ollama=false; fi
  if [ "$BACKEND" = ollama ]; then [ "$ollama" = true ]; else [ "$ollama" = false ] && mine "$n"; fi
}

# ollama_handed_off <pr> <issue>: Ollama failed this PR (issue labeled
# ollama-failed), it exceeded the revision limit, or Ollama can't revise it, so
# Claude takes it over.
ollama_handed_off() {
  issue_has_label "$2" ollama-failed && return 0
  [ "$(change_requests "$1")" -gt "${AGENT_MAX_REVISIONS:-3}" ] && return 0
  ollama_stranded "$1" "$2"
}

# ollama_stranded <pr> <issue>: change requests have waited
# OLLAMA_STRANDED_HOURS (3) and the Ollama worker is down or paused (#888).
# Only the Claude slot for the issue takes it, and only once ollama-failed is on
# the issue, so Ollama can't pick the PR up again when it returns.
ollama_stranded() {
  [ "$BACKEND" != ollama ] && mine "$2" || return 1
  local since
  since=$(changes_pending_since "$1") || return 1
  case "$since" in ''|*[!0-9]*) return 1 ;; esac
  [ $(( $(date +%s) - since )) -ge $(( ${OLLAMA_STRANDED_HOURS:-3} * 3600 )) ] || return 1
  ! ollama_up || ollama_paused || return 1
  gh api -X POST "repos/$REPO/issues/$2/labels" -f "labels[]=ollama-failed" >/dev/null || return 1
  log "PR #$1: Ollama can't revise it; handing to Claude"
  # No OLLAMA_FAIL_MARKER: no attempt ran, so the circuit breaker mustn't count it.
  gh issue comment "$2" -R "$REPO" --body "Agent run ${GITHUB_RUN_ID:-local}: Ollama is down or paused and PR #$1 is waiting for a revision; handing to Claude." >/dev/null || true
}

# changes_pending_since <pr>: epoch of the latest review if it requested changes
# to the current head; prints nothing otherwise.
changes_pending_since() {
  gh pr view "$1" -R "$REPO" --json headRefOid,comments \
    --jq ".headRefOid as \$head | [$(agent_comments_jq)"'select(.body | startswith("**Review (")) | {at: .createdAt, r: (.body | capture("<!-- circle-review sha=(?<s>[0-9a-f]+) verdict=(?<v>[a-z]+) -->"))}] | last | select(. != null and .r.s == $head and .r.v == "changes") | .at | fromdateiso8601'
}

# Work in progress per worker: at most AGENT_WIP (1) open PRs. A worker
# finishes (revises until merged) before starting anything new. A PR waiting
# for the human's approval (awaiting-human, product.sh human_hold) is done from
# the worker's side, so it doesn't count: with it counted, each worker holding
# one sat idle until the human approved it (2026-12-27). It still counts
# toward AGENT_MAX_OPEN_PRS.
over_my_wip() {
  local pr n=0
  for pr in $(gh pr list -R "$REPO" --state open --label agent --limit 200 --json number,labels \
      --jq '.[] | select([.labels[].name] | index("awaiting-human") | not) | .number'); do
    owns_pr "$pr" && n=$((n + 1))
  done
  [ "$n" -ge "${AGENT_WIP:-1}" ] || return 1
  log "$n open PR(s) of mine (WIP ${AGENT_WIP:-1}); finishing those before new work"
}

step() {
  local item rc=0
  if [ "$BACKEND" = ollama ]; then
    # Dedicated fwd worker: small issues only; Claude still reviews every PR.
    ollama_up || { log "Ollama at $OLLAMA_URL is down or lacks $OLLAMA_MODEL"; return 1; }
    if ollama_paused; then log "Ollama circuit breaker open: last ${OLLAMA_BREAKER_N:-3} attempts failed; pausing ${OLLAMA_PAUSE_HOURS:-4}h"; return 1; fi
    item=$(next_revision)
    if [ -n "$item" ]; then
      REVISED+="$item "
      revise "$item" ollama || {
        # Hand the PR to a Claude slot rather than orphaning it.
        local n; n=$(gh pr view "$item" -R "$REPO" --json headRefName --jq .headRefName)
        gh issue comment "${n#agent/issue-}" -R "$REPO" --body "Agent run ${GITHUB_RUN_ID:-local}: Ollama revision of PR #$item failed; handing to Claude."$'\n'"$OLLAMA_FAIL_MARKER" >/dev/null || true
        gh api -X POST "repos/$REPO/issues/${n#agent/issue-}/labels" -f "labels[]=ollama-failed" >/dev/null || true
        git checkout -q main || true
      }
      return 0
    fi
    over_wip_cap && return 1
    over_my_wip && return 1
    item=$(next_issue ollama)
    [ -n "$item" ] || return 1
    GIVE_UP_LABEL=ollama-failed work_on "$item" ollama || true
    return 0
  fi
  item=$(next_revision)
  if [ -n "$item" ]; then
    REVISED+="$item "
    revise "$item" claude || rc=$?
  else
    over_wip_cap && return 1
    over_my_wip && return 1
    item=$(next_issue claude)
    [ -n "$item" ] || return 1
    work_on "$item" claude || rc=$?
  fi
  [ $rc -eq 75 ] && { log "Claude usage limit reached"; return 2; }
  return 0
}

single() {
  local issue=$1 rc=0
  if [ "$BACKEND" != ollama ]; then
    work_on "$issue" claude || rc=$?
    [ $rc -eq 75 ] || return 0
    [ "$BACKEND" = auto ] || return 0
  fi
  if issue_has_label "$issue" risk:low; then work_on "$issue" ollama; else log "#$issue isn't risk:low; Ollama won't take it"; fi
}

main() {
  # One EXIT handler: release the issue label, then log elapsed time so ops can
  # verify idle runs end in seconds (#759).
  trap 'release_issue || true; log_elapsed' EXIT
  [ -n "${AGENT_SKIP:-}" ] && return 0
  secrets_present || return 0
  sandbox_ready || return 1
  # Workers start together; stagger them so they don't race on the same API reads.
  [ "$BACKEND" = claude ] && sleep $(( AGENT_SLOT * 20 ))
  ensure_labels
  reap_in_progress || true
  if [ -n "${AGENT_ISSUE:-}" ]; then single "$AGENT_ISSUE"; return 0; fi
  # One step per run: implement one issue or revise one PR, then exit. The
  # next run starts fresh (current scripts, clean pod); merges, change
  # requests and new issues are what trigger it.
  local rc=0
  step || rc=$?
  case $rc in
    # Did something: run again for the next step (a revision, or the next
    # issue once this PR merges). Idle runs don't re-trigger, so this stops.
    0) log "did one step; re-triggering"
       # The workflow's GITHUB_TOKEN (CI_TOKEN, actions: write) dispatches; the
       # PAT may lack the actions scope. Log why if it still fails (#556, #422).
       local err
       err=$(GH_TOKEN="${CI_TOKEN:-$GH_TOKEN}" gh workflow run agent.yml -R "$REPO" 2>&1 >/dev/null) \
         || log "re-trigger failed: $err" ;;
    1) log "nothing to do" ;;
    *) log "stopped (rc=$rc)" ;;
  esac
}

# Skip when sourced (scripts/test-owns-pr.sh).
if [ "${BASH_SOURCE[0]}" = "$0" ]; then main "$@"; fi
