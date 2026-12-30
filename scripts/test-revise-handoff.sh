#!/usr/bin/env bash
# Which revise() failures hand an Ollama PR to Claude (#949): runs step() over a
# real revise() and a real git repo with a local origin; gh, the model and the
# checks are stubbed.
set -uo pipefail
ROOT=$(cd "$(dirname "$0")/.." && pwd)
cd "$ROOT"
TMP=$(mktemp -d); trap 'rm -rf "$TMP"' EXIT
export LOGDIR="$TMP/logs" GH_TOKEN=x GITHUB_REPOSITORY=o/r GITHUB_RUN_ID=77 HOME="$TMP/home"
mkdir -p "$HOME"
export GIT_CONFIG_GLOBAL="$TMP/gitconfig"
# shellcheck source=scripts/agent.sh
. scripts/agent.sh
set +e
git config --global user.name t
git config --global user.email t@example.com

B=agent/issue-6
ollama_up() { return 0; }
ollama_paused() { return 1; }
next_revision() { echo 6; }
change_requests() { echo 1; }
agent_login() { echo bot; }
drop_lock_noise() { :; }
gh() {
  case "$*" in
    "pr view 6 "*headRefName*) echo "$B" ;;
    "pr view "*) echo text ;;
    *) echo "$*" >> "$TMP/calls" ;;
  esac
}
# The model does $MODEL (a shell snippet) on each call and exits $MODEL_RC.
run_model() { eval "$MODEL"; return "$MODEL_RC"; }
# Each call to checks takes the next status from $CHECKS (the last one repeats).
checks() {
  local rc=${CHECKS%% *}
  case "$CHECKS" in *" "*) CHECKS=${CHECKS#* } ;; esac
  return "$rc"
}

# setup <none|clean|conflict>: a fresh origin whose PR branch is level with,
# cleanly behind, or in conflict with main.
setup() {
  cd "$TMP" && rm -rf origin work
  git init -q --bare -b main origin
  git clone -q origin work 2>/dev/null && cd work || exit 1
  git symbolic-ref HEAD refs/heads/main
  echo base > f; echo .agent > .gitignore
  git add -A && git commit -qm base && git push -q origin main
  git checkout -q -b "$B" && echo pr > f && git commit -qam pr && git push -q origin "$B"
  git checkout -q main
  case "$1" in
    clean) echo m > other && git add other && git commit -qm main && git push -q origin main ;;
    conflict) echo main > f && git commit -qam main && git push -q origin main ;;
  esac
  : > "$TMP/calls"; REVISED=" "
}

fail=0
bad() { echo "FAIL: $name: $*" >&2; fail=1; }
# run <name> <backend> <setup> <handoff|pushed|kept>
run() {
  name=$1
  local backend=$2 want=$4 before after rc=0
  setup "$3"
  before=$(git rev-parse "origin/$B")
  BACKEND=$backend step > "$TMP/out" 2>&1 || rc=$?
  [ "$rc" = 0 ] || bad "step = $rc"
  after=$(git ls-remote origin "refs/heads/$B" | cut -f1)
  [ "$(git branch --show-current)" = main ] || bad "not back on main"
  [ -z "$(git status --porcelain)" ] || bad "tree left dirty"
  if [ "$want" = handoff ]; then
    grep -q 'repos/o/r/issues/6/labels -f labels\[\]=ollama-failed' "$TMP/calls" || bad "no handoff"
  else
    grep -q ollama-failed "$TMP/calls" && bad "handed off"
  fi
  if [ "$want" = pushed ]; then
    [ "$after" != "$before" ] || [ -n "$REPLIED" ] || bad "nothing pushed"
    grep -q 'labels/changes-requested' "$TMP/calls" || bad "label not cleared"
  else
    [ "$after" = "$before" ] || bad "branch was pushed"
    grep -q 'labels/changes-requested' "$TMP/calls" && bad "label cleared"
  fi
}

FIX='echo fixed > f; git add f; git commit -qm fix'
MODEL_RC=0 CHECKS=0 REPLIED=

MODEL=$FIX; run "fix committed" ollama none pushed
MODEL='echo fixed > f'; run "fix left uncommitted" ollama none pushed
MODEL=$FIX MODEL_RC=124; run "timeout after a good fix" ollama none pushed
MODEL=: ; run "model failed, nothing done" ollama none handoff
run "model failed after a clean merge" ollama clean handoff
MODEL_RC=0
run "nothing done" ollama none handoff
run "only the merge of main" ollama clean handoff
MODEL='echo no > .agent/reply.md' REPLIED=1; run "reply only" ollama none pushed
grep -q '^pr comment 6 ' "$TMP/calls" || bad "reply not posted"
REPLIED=
MODEL=: ; run "conflicts left" ollama conflict handoff
MODEL='git add -A; git commit -qm markers'; run "conflict markers committed" ollama conflict handoff
MODEL=$FIX; run "conflicts resolved" ollama conflict pushed
CHECKS="1 1"; run "checks still failing" ollama none handoff
CHECKS="1 0"; run "checks repaired" ollama none pushed
CHECKS=0
# Not the model's doing: a rejected push or a missing branch is retried later.
MODEL="$FIX; printf '#!/bin/sh\nexit 1\n' > ../origin/hooks/pre-receive; chmod +x ../origin/hooks/pre-receive"
run "push rejected" ollama none kept
B=agent/issue-6 MODEL=$FIX
gh() { case "$*" in "pr view 6 "*headRefName*) echo agent/issue-6-gone ;; *) echo "$*" >> "$TMP/calls" ;; esac; }
run "branch can't be fetched" ollama none kept
gh() {
  case "$*" in
    "pr view 6 "*headRefName*) echo "$B" ;;
    "pr view "*) echo text ;;
    *) echo "$*" >> "$TMP/calls" ;;
  esac
}
# Claude is never handed off, and pushes even when its checks still fail.
CHECKS="1 1"; run "claude, checks failing" claude none pushed
CHECKS=0 MODEL=: ; run "claude, conflicts left" claude conflict kept

# The prompt carries the latest real review, not a later comment that only
# names the marker.
name="bare marker name in a comment"
COMMENTS=$(jq -n '{comments: [
  "**Review (changes)** real-review\n<!-- circle-review sha=abc verdict=changes -->",
  "**Builder reply** the circle-review summary is wrong"
  | {author: {login: "bot"}, body: .}]}')
gh() {
  case "$*" in
    "pr view 6 "*headRefName*) echo "$B" ;;
    "pr view "*"--json comments"*) jq -r "${@: -1}" <<<"$COMMENTS" ;;
    "pr view "*) echo text ;;
    *) echo "$*" >> "$TMP/calls" ;;
  esac
}
MODEL=$FIX CHECKS=0; run "$name" claude none pushed
grep -q real-review "$LOGDIR/prompt-pr6.md" || bad "review missing from prompt"
grep -q 'summary is wrong' "$LOGDIR/prompt-pr6.md" && bad "bare mention taken as the review"

[ $fail = 0 ] && echo ok
exit $fail
