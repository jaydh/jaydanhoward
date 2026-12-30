# Shared helpers for scripts/agent.sh (builder) and scripts/product.sh (product/review).
# Sourced, not executed. Expects GH_TOKEN etc. as documented in those scripts.

# Token handling (#1042). /proc/<pid>/environ shows the environment a process
# was exec'd with, whatever it unsets later, and model-written code runs as this
# script's uid. So entry scripts call hide_tokens, which re-execs them without
# the tokens and hands the values over on fd 3. They then live only in
# unexported shell variables, exported per command to gh, claude and the git
# commands that talk to the remote.
#
# Guaranteed: no token is in the environ of the script or its subshells.
# hide_tokens alone is not a sandbox. The boundary is SANDBOX_USER (#1180, see
# "Sandbox" below): the model and checks() run as that user, which can't read
# this script's processes or write anything it runs.
TOKENS_HIDDEN=
if [ -n "${CIRCLE_TOKENS_FD:-}" ]; then
  TOKENS_HIDDEN=1
  # Read and close before anything is spawned.
  while IFS= read -r line <&3; do eval "$line"; done
  exec 3<&-
  unset CIRCLE_TOKENS_FD line
fi

# hide_tokens "$@": call from an entry script, with its arguments, right after
# sourcing this file. Returns at once if no token is exported.
hide_tokens() {
  local v line blob=
  local -a drop=()
  [ -z "$TOKENS_HIDDEN" ] || return 0
  for v in GH_TOKEN GITHUB_TOKEN CI_TOKEN CLAUDE_CODE_OAUTH_TOKEN; do
    [ -n "${!v+set}" ] || continue
    printf -v line '%s=%q' "$v" "${!v}"
    blob+=$line$'\n'
    drop+=(-u "$v")
  done
  [ "${#drop[@]}" -gt 0 ] || return 0
  # A here-string, not a process substitution, which would fork a holder.
  CIRCLE_TOKENS_FD=3 exec env "${drop[@]}" "$BASH" "$0" "$@" 3<<<"$blob"
}

# A caller's own GH_TOKEN=... prefix (CI_TOKEN calls) still wins. Programs that
# run gh themselves (xargs, child scripts) don't go through these.
gh() { GH_TOKEN="${GH_TOKEN-}" command gh "$@"; }
git() {
  case "${1-}" in
    fetch|pull|push) GH_TOKEN="${GH_TOKEN-}" command git "$@" ;;
    *) command git "$@" ;;
  esac
}

REPO="${GITHUB_REPOSITORY:-jaydh/jaydanhoward}"
BACKEND="${AGENT_BACKEND:-auto}"
LOGDIR="${LOGDIR:-.agent-logs}"
MAX_TURNS="${AGENT_MAX_TURNS:-150}"
mkdir -p "$LOGDIR"

# In the job container we run as root, but the checkout is owned by the
# runner's uid, so git refuses the repo ("dubious ownership") unless trusted.
git config --global --add safe.directory "$PWD"
git config user.name "site-agent"
git config user.email "site-agent@users.noreply.github.com"

# The workflows check out with persist-credentials: false, so the PAT is not
# written to .git/config. git gets it from GH_TOKEN at call time instead: without that variable the helper has nothing.
# The empty value first drops any helper configured elsewhere for github.com.
git_auth_from_env() {
  local i=${GIT_CONFIG_COUNT:-0} v
  # shellcheck disable=SC2016  # git's shell expands this, not ours
  for v in '' '!f() { [ "$1" != get ] || [ -z "${GH_TOKEN:-}" ] || printf "username=x-access-token\npassword=%s\n" "$GH_TOKEN"; }; f'; do
    export "GIT_CONFIG_KEY_$i=credential.https://github.com.helper" "GIT_CONFIG_VALUE_$i=$v"
    i=$((i + 1))
  done
  export GIT_CONFIG_COUNT=$i
}
git_auth_from_env

log() { echo "[${AGENT_ROLE:-agent}] $*" >&2; }

# Default per-step model timeout (seconds), kept under the calling job's
# timeout-minutes (product 30, ops 60, builder 90) so a caller that forgets to
# set MODEL_TIMEOUT cannot outlive its job. MODEL_TIMEOUT overrides.
default_model_timeout() {
  case "${AGENT_ROLE:-}" in
    product*) echo 1500 ;;  # product.yml sets AGENT_ROLE=product-<slot>
    *) echo 2400 ;;         # ops and builder (builder-<n>, or unset)
  esac
}
MODEL_TIMEOUT_DEFAULT=$(default_model_timeout)

# Global start time: the EXIT trap fires after main returns, so a `local` would
# be out of scope there (and unbound under set -u).
T0=$SECONDS
# log_elapsed: never fails, so an EXIT trap can't change the exit status (#759).
log_elapsed() { log "exit after $((SECONDS - ${T0:-$SECONDS}))s" || true; }

ensure_labels() {
  local l
  for l in "agent:ready:0e8a16" "agent:in-progress:fbca04" "agent:needs-help:d93f0b" \
           "risk:low:c2e0c6" "risk:high:b60205" "agent:0052cc" "priority:b60205" "ollama-failed:cccccc" \
           "agent:approved:0e8a16" "changes-requested:d93f0b" "agent:stale:cccccc" "needs-human:5319e7" \
           "agent:backlog:c5def5" "awaiting-human:5319e7" "human:approved:0e8a16"; do
    gh label create "${l%:*}" -R "$REPO" --color "${l##*:}" 2>/dev/null || true
  done
}

# next_issue [extra --label args...]: oldest open agent:ready issue that isn't
# in progress or blocked and whose "Depends on #N" issues are all closed.
# Worker partitioning. Several builders run at once: Claude worker k of N
# owns issues and PRs whose number % N == k (race-free without locks); the
# Ollama worker owns risk:low issues while fwd is healthy.
AGENT_SLOT=${AGENT_SLOT:-0}
AGENT_SLOTS=${AGENT_SLOTS:-1}
mine() { [ $(( $1 % AGENT_SLOTS )) -eq "$AGENT_SLOT" ]; }

ollama_up() {
  curl -fsS -m 5 "$OLLAMA_URL/api/tags" 2>/dev/null | grep -q "\"${OLLAMA_MODEL%%:*}"
}

# Work-in-progress cap. Builders open PRs faster than review and the serial
# merge can land them (2026-12-13: 58 opened vs 48 merged in 12h, 40+ open).
# At or above the cap, builders only revise their open PRs and the product
# loop stops grooming new issues, until merges bring the count back down.
AGENT_MAX_OPEN_PRS=${AGENT_MAX_OPEN_PRS:-15}
over_wip_cap() {
  local n
  n=$(gh pr list -R "$REPO" --state open --label agent --limit 200 --json number --jq length 2>/dev/null) || return 1
  [ "$n" -ge "$AGENT_MAX_OPEN_PRS" ] || return 1
  log "$n open agent PRs (cap $AGENT_MAX_OPEN_PRS); not starting new work"
}

# Ready-queue cap (the human's call, 2026-12-26): follow-ups were filed faster
# than builders closed them (Dec 22-25: 227 opened, 145 closed; 100+ workable).
# Past AGENT_READY_CAP workable issues, new follow-ups are filed as
# agent:backlog; product.sh (balance_queue) moves them up as the queue drains
# and moves the newest non-priority ones down when it is over the cap.
AGENT_READY_CAP=${AGENT_READY_CAP:-50}

# workable_count: open agent:ready issues a builder could pick up. Stuck ones
# keep agent:ready, so they are filtered out here; the limit is high so the list
# isn't truncated before filtering (#1097). Fails if the lookup does.
workable_count() {
  gh issue list -R "$REPO" --state open --label agent:ready --author "$(owner_login)" --limit 500 --json labels \
    --jq '[.[] | select([.labels[].name] | (index("agent:in-progress") or index("agent:needs-help") or index("needs-human")) | not)] | length'
}

# next_issue [claude|ollama]
next_issue() {
  local who=${1:-claude} n dep ok filter
  if [ "$who" = ollama ]; then
    filter='(index("risk:low")) and ((index("ollama-failed")) | not)'
  elif ollama_up; then
    # fwd takes the small ones unless it already failed at them
    filter='((index("risk:low")) | not) or (index("ollama-failed"))'
  else
    filter='true'
  fi
  for n in $(gh issue list -R "$REPO" --state open --label agent:ready --author "$(owner_login)" --limit 200 \
      --json number,labels \
      --jq "[.[] | select([.labels[].name] | ((index(\"agent:in-progress\") or index(\"agent:needs-help\") or index(\"needs-human\")) | not) and ($filter))]
            | sort_by((([.labels[].name] | index(\"priority\")) | not), .number) | .[].number"); do
    [ "$who" = ollama ] || mine "$n" || continue
    ok=1
    for dep in $(gh issue view "$n" -R "$REPO" --json body --jq .body | grep -oiE 'depends on #[0-9]+' | grep -oE '[0-9]+'); do
      [ "$(gh issue view "$dep" -R "$REPO" --json state --jq .state)" = CLOSED ] || { ok=0; break; }
    done
    [ $ok = 1 ] && { echo "$n"; return 0; }
  done
}

issue_has_label() { gh issue view "$1" -R "$REPO" --json labels --jq '[.labels[].name]' | jq -e --arg l "$2" 'index($l)' >/dev/null; }

# Sandbox (#1180). Model-written code runs as SANDBOX_USER, a second
# unprivileged user created by scripts/sandbox-setup.sh, in its own clone under
# SANDBOX_DIR. This script's repository stays on main and is never checked out
# to model-written content. Only two things come back: commits, as a bundle
# (work_publish), and .agent/ files, read as the sandbox user (work_get). So a
# symlink there can't read anything of ours.
# With SANDBOX_USER empty everything runs in place; entry scripts refuse that
# unless AGENT_UNSANDBOXED=1, which only tests set (sandbox_ready).
SANDBOX_USER=${SANDBOX_USER:-}
SANDBOX_DIR=${SANDBOX_DIR:-/var/tmp/circle-sandbox}
SANDBOX_PATH=${SANDBOX_PATH:-/usr/local/cargo/bin:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin}

# sandbox_exec <command...>: as the sandbox user, in its clone, with a clean
# environment. Variables named in SANDBOX_KEEP are passed through sudo (not on
# a command line, which every user can read).
sandbox_exec() {
  local v
  local -a vars=(HOME="$SANDBOX_DIR/home" PATH="$SANDBOX_PATH" SHELL=/bin/bash
    CARGO_HOME="$SANDBOX_DIR/home/.cargo" CARGO_TARGET_DIR="$SANDBOX_DIR/target" DISABLE_AUTOUPDATER=1)
  for v in CI GITHUB_ACTIONS LANG LC_ALL RUSTUP_HOME RUSTC_WRAPPER SCCACHE_DIR SCCACHE_CACHE_SIZE \
      CARGO_INCREMENTAL CARGO_BUILD_JOBS CARGO_PROFILE_DEV_DEBUG CARGO_PROFILE_TEST_DEBUG RUST_TEST_THREADS \
      CHECKS_CARGO_JOBS CHECKS_TEST_THREADS CHECKS_TEST_TIMEOUT; do
    [ -z "${!v+set}" ] || vars+=("$v=${!v}")
  done
  sudo -n -u "$SANDBOX_USER" ${SANDBOX_KEEP:+--preserve-env="$SANDBOX_KEEP"} -- env "${vars[@]}" \
    bash -c 'cd "$1" 2>/dev/null || cd /; shift; exec "$@"' _ "$SANDBOX_DIR/repo" "$@"
}

# sandbox_kill: end every process of the sandbox user. If one survives, stop
# the whole script rather than go on beside it. The uid test keeps a
# misconfigured SANDBOX_USER from killing this script's own processes.
sandbox_kill() {
  local uid i f left
  # shellcheck disable=SC2016  # expanded by the inner shell
  SANDBOX_KEEP='' sandbox_exec bash -c '[ "$(id -u)" = "$1" ] || kill -9 -1' _ "$(id -u)" </dev/null >/dev/null 2>&1 || true
  uid=$(id -u "$SANDBOX_USER") || uid=
  [ "$uid" != "$(id -u)" ] || return 0
  for ((i = 0; i < 50; i++)); do
    left=
    for f in /proc/[0-9]*/status; do
      # Zombies hold no code; the container's init may never reap them.
      awk -v u="$uid" '/^State:/ { z = ($2 == "Z") } /^Uid:/ { if ($2 == u && !z) found = 1 } END { exit !found }' "$f" 2>/dev/null \
        && { left=$f; break; }
    done
    [ -n "$left" ] || return 0
    sleep 0.1
  done
  log "a sandbox process survived ($left); stopping"
  kill -TERM $$
  exit 1
}

# in_sandbox <command...>: sandbox_exec, leaving no process behind.
in_sandbox() {
  local rc=0
  sandbox_exec "$@" || rc=$?
  sandbox_kill
  return $rc
}

# sandbox_session: a fresh sandbox HOME, so nothing an earlier run of model
# code planted there (claude settings, git or cargo config) meets the next
# one, which may hold the Claude token.
sandbox_session() {
  [ -n "$SANDBOX_USER" ] || return 0
  sandbox_kill
  # shellcheck disable=SC2016  # expanded by the inner shell
  in_sandbox bash -c '
    set -e
    cd "$1"
    [ ! -d home ] || [ -L home ] || chmod -R u+rwX home
    rm -rf home
    mkdir home home/.cargo
    for d in registry git; do
      [ ! -d "$2/$d" ] || ln -s "$2/$d" "home/.cargo/$d"
    done
    git config --global user.name site-agent
    git config --global user.email site-agent@users.noreply.github.com
    git config --global --add safe.directory "*"
  ' _ "$SANDBOX_DIR" "${CARGO_HOME:-/usr/local/cargo}" </dev/null || { log "could not reset the sandbox"; kill -TERM $$; exit 1; }
}

# work <command...>: run it on the work tree.
work() {
  if [ -n "$SANDBOX_USER" ]; then in_sandbox "$@" </dev/null; else "$@"; fi
}

# work_fn <function> [args...]: work, for one of this file's functions.
work_fn() {
  if [ -n "$SANDBOX_USER" ]; then
    in_sandbox env LOCK_EQUIV="$LOCK_EQUIV" bash -c "$(declare -f "$1"); \"\$@\"" _ "$@" </dev/null
  else
    "$@"
  fi
}

# work_checkout <branch|--detach> <start>: a work tree at <start>, with an
# empty .agent/. In the sandbox it is a new clone of this repository. Whatever
# <start> has committed under .agent/ is removed: it would read as model output
# (a PR could approve itself with a force-added .agent/review.json).
work_checkout() {
  local -a to=(-B "$1")
  [ "$1" != --detach ] || to=(--detach)
  if [ -z "$SANDBOX_USER" ]; then
    git checkout -q "${to[@]}" "$2" && rm -rf .agent && mkdir -p .agent
    return
  fi
  sandbox_session
  # shellcheck disable=SC2016  # expanded by the inner shell
  in_sandbox bash -c '
    set -e
    cd "$1"
    for d in repo target; do
      [ ! -d "$d" ] || [ -L "$d" ] || chmod -R u+rwX "$d"
      rm -rf "$d"
    done
    git init -q -b sandbox-init repo
    cd repo
    git fetch -q "$2" "+refs/remotes/*:refs/remotes/*" "+refs/heads/main:refs/heads/main"
    shift 2
    git checkout -q "$@"
    rm -rf .agent && mkdir -p .agent
  ' _ "$SANDBOX_DIR" "$PWD" "${to[@]}" "$2" </dev/null
}

# work_fresh: a clean sandbox clone of main, for models that only read the
# tree. In place there is nothing to do.
work_fresh() { [ -z "$SANDBOX_USER" ] || work_checkout --detach main; }

# work_publish <branch>: bring the sandbox's branch into this repository (to
# push it). A bundle is plain data: nothing from the sandbox's git config or
# hooks comes with it.
work_publish() {
  [ -n "$SANDBOX_USER" ] || return 0
  [ "$1" != main ] || return 1
  local b rc=0
  b=$(mktemp) || return 1
  { in_sandbox timeout 300 git bundle create -q - "refs/heads/$1" </dev/null >"$b" \
    && git -c fetch.fsckObjects=true fetch -q --no-tags "$b" "+refs/heads/$1:refs/heads/$1"; } || rc=1
  rm -f "$b"
  return $rc
}

# work_get <path>...: copy files the model wrote (.agent/...) out of the
# sandbox, at most 1 MiB each.
work_get() {
  [ -n "$SANDBOX_USER" ] || return 0
  local f
  for f in "$@"; do
    mkdir -p "$(dirname "$f")"
    rm -f "$f"
    # shellcheck disable=SC2016  # expanded by the inner shell
    in_sandbox timeout 30 bash -c '[ -f "$1" ] && head -c 1048576 -- "$1"' _ "$f" </dev/null >"$f" || rm -f "$f"
  done
}

# sandbox_check: fail unless the sandbox user is a different user who can't
# change anything this script (or a later step of the job) runs or trusts:
# its PATH, HOME, repository, and the runner's directories, including by
# renaming a parent of one. It must also be unable to read or enter the
# directories where the runner keeps step env, tokens included.
sandbox_check() {
  local uid out d
  local -a path=() trees=("$HOME" "$PWD") secret=()
  uid=$(id -u "$SANDBOX_USER") || return 1
  [ "$uid" != "$(id -u)" ] && [ "$uid" != 0 ] || { log "SANDBOX_USER must be another unprivileged user"; return 1; }
  IFS=: read -ra path <<<"$PATH"
  for d in "${RUNNER_ROOT:-/__w}"/{_actions,_temp,_tool} /__e /github; do
    [ ! -e "$d" ] || trees+=("$d")
  done
  for d in "${RUNNER_ROOT:-/__w}/_temp" /github; do
    [ ! -e "$d" ] || secret+=("$d")
  done
  # shellcheck disable=SC2016  # expanded by the inner shell
  out=$(in_sandbox bash -c '
    walk() {
      local p=$1
      case $p in /*) ;; *) echo "relative path: $p"; return ;; esac
      if [ ! -e "$p" ]; then
        while [ ! -e "$p" ]; do p=$(dirname "$p"); done
        [ ! -w "$p" ] || echo "can be created: $1"
      fi
      while :; do
        # A sticky parent (/tmp) does not let others rename what is in it.
        if [ -w "$p" ] && { [ "$p" = "$1" ] || [ ! -k "$p" ]; }; then echo "writable: $p"; fi
        [ "$p" != / ] || break
        p=$(dirname "$p")
      done
    }
    s=$1
    shift
    while [ "$s" -gt 0 ]; do
      if [ -r "$1" ] || [ -x "$1" ]; then echo "readable: $1"; fi
      shift
      s=$((s - 1))
    done
    n=$1
    shift
    i=0
    for p; do
      walk "$p"
      if [ "$i" -lt "$n" ]; then
        find -L "$p" -maxdepth 1 -writable 2>/dev/null
      else
        find "$p" -writable -not -type l 2>/dev/null
      fi
      i=$((i + 1))
    done
    echo checked
  ' _ "${#secret[@]}" "${secret[@]}" "${#path[@]}" "${path[@]}" "${trees[@]}" </dev/null) || true
  [ "$out" = checked ] || { log "sandbox check failed: ${out:-cannot run as $SANDBOX_USER}"; return 1; }
}

sandbox_ready() {
  [ "${AGENT_UNSANDBOXED:-}" != 1 ] || return 0
  [ -n "$SANDBOX_USER" ] || { log "SANDBOX_USER is not set; not running model code as this user"; return 1; }
  sandbox_check
}

# Only the tail: the model's own output may mention quotas or limits (circle has
# storage quotas), which must not read as Claude running out of usage.
is_usage_limit() { tail -n 15 "$1" | grep -qiE 'usage limit|limit (has been )?reached|hit your (usage )?limit|out of (extra )?usage|credit balance is too low|rate_limit_error|overloaded_error'; }

# run_model <backend> <prompt-file> <log-file>; returns claude's exit status.
run_model() {
  local backend=$1 prompt=$2 logf=$3
  # Hard wall-clock cap: a model can wedge itself (e.g. a wait loop that never
  # matches); timeout exits 124, treated as an ordinary failed attempt.
  local -a cmd=(timeout --kill-after=30 "${MODEL_TIMEOUT:-$MODEL_TIMEOUT_DEFAULT}" claude -p --max-turns "$MAX_TURNS" --dangerously-skip-permissions --output-format text)
  # Sandboxed, sudo drops the environment; in place, env drops the tokens.
  local -a run=(env -u GH_TOKEN -u GITHUB_TOKEN -u CI_TOKEN)
  if [ -n "$SANDBOX_USER" ]; then
    sandbox_session
    run=(in_sandbox)
  elif [ "$backend" = ollama ]; then
    run+=(-u CLAUDE_CODE_OAUTH_TOKEN)
  fi
  # Ollama context: 32k left little room after the CLI's own prompt (#708).
  if [ "$backend" = ollama ]; then
    "${run[@]}" env ANTHROPIC_BASE_URL="$OLLAMA_URL" ANTHROPIC_AUTH_TOKEN=ollama ANTHROPIC_API_KEY="" \
      CLAUDE_CODE_MAX_CONTEXT_TOKENS="${OLLAMA_CONTEXT:-65536}" \
      "${cmd[@]}" --model "$OLLAMA_MODEL" < "$prompt" > "$logf" 2>&1
  else
    CLAUDE_CODE_OAUTH_TOKEN="${CLAUDE_CODE_OAUTH_TOKEN-}" SANDBOX_KEEP=CLAUDE_CODE_OAUTH_TOKEN \
      "${run[@]}" "${cmd[@]}" < "$prompt" > "$logf" 2>&1
  fi
}

# checks: the CLAUDE.md gate. Cargo parallelism is capped (CHECKS_CARGO_JOBS,
# default 4) so builders sharing a runner node don't get OOM-killed (exit 137, #722).
# It builds and runs model-written code, so it runs in the sandbox (this same
# function, there, with SANDBOX_USER unset).
checks() {
  if [ -n "${SANDBOX_USER:-}" ]; then
    sandbox_session
    in_sandbox bash -c "$(declare -f checks); SANDBOX_USER=; checks" </dev/null
    return
  fi
  (
    unset GH_TOKEN GITHUB_TOKEN CI_TOKEN CLAUDE_CODE_OAUTH_TOKEN
    jobs=${CHECKS_CARGO_JOBS:-4}
    python3 scripts/lint-workflows.py \
      && (cd foster-server && cargo fmt --check && CARGO_BUILD_JOBS=$jobs cargo clippy --all-targets --locked -- -D warnings \
        && CARGO_BUILD_JOBS=$jobs timeout --kill-after=30 "${CHECKS_TEST_TIMEOUT:-1800}" cargo test --locked -- --test-threads="${CHECKS_TEST_THREADS:-4}") \
      && (cd widgets && cargo fmt --all --check \
        && CARGO_BUILD_JOBS=$jobs cargo clippy --workspace --all-targets --target wasm32-unknown-unknown --locked -- -D warnings)
  )
}

# Read at source time, not at call time: builders call drop_lock_noise with a PR
# branch (or the model's edits) checked out while holding GH_TOKEN, and must not
# run that tree's copy.
LOCK_EQUIV=$(cat "$(dirname "${BASH_SOURCE[0]}")/lock_equiv.py")

# Revert Cargo.lock to the base's when it only differs by line order (cargo
# noise), whether the reorder is uncommitted or already committed on the branch.
# Packages are compared block-by-block so that swapping versions/checksums
# between packages is caught (a plain sorted-line comparison would miss it).
# The caller's next commit records the restore; history is never rewritten.
# Usage: drop_lock_noise [base-ref]   (default: main)
drop_lock_noise() {
  local base=${1:-main}
  git cat-file -e "$base:Cargo.lock" 2>/dev/null || return 0
  [ -f Cargo.lock ] || return 0

  # Fast path: byte-identical → nothing to do.
  cmp -s Cargo.lock <(git show "$base:Cargo.lock") && return 0

  # Structural check: compare packages block-by-block (not line-by-line) so
  # that two packages swapping versions is caught.
  local tmpdir
  tmpdir=$(mktemp -d) || return 0
  trap 'rm -rf "$tmpdir"' RETURN

  git show "$base:Cargo.lock" > "$tmpdir/base"
  cp Cargo.lock "$tmpdir/cur"

  if [ -n "$LOCK_EQUIV" ] && python3 -I -c "$LOCK_EQUIV" "$tmpdir/base" "$tmpdir/cur"; then
    git show "$base:Cargo.lock" > Cargo.lock
  fi
}

file_followups() {
  local issue=$1 f=.agent/followups.md
  [ -f "$f" ] || return 0
  # Titles of open issues and PRs, so near-duplicates are dropped, not refiled.
  { gh issue list -R "$REPO" --state open --limit 300 --json title --jq '.[].title'
    gh pr list -R "$REPO" --state open --limit 100 --json title --jq '.[].title'
  } > "$LOGDIR/open-titles.txt" 2>/dev/null || : > "$LOGDIR/open-titles.txt"
  python3 "$(dirname "${BASH_SOURCE[0]}")/followups_filter.py" "$f" "$issue" "$LOGDIR/open-titles.txt" > "$LOGDIR/followups.jsonl"
  # Fails closed: if the queue can't be counted, new work goes to the backlog.
  local ready
  ready=$(workable_count 2>/dev/null) || ready=$AGENT_READY_CAP
  while IFS= read -r line; do
    local labels="agent:ready,agent"
    if [ "$(jq -r .low <<<"$line")" = true ]; then labels+=",risk:low"; else labels+=",risk:high"; fi
    # Work only a human can do is never queued for a builder.
    if [ "$(jq -r .human <<<"$line")" = true ]; then
      labels="needs-human,agent"
    elif [ "$ready" -ge "$AGENT_READY_CAP" ]; then
      labels="agent:backlog${labels#agent:ready}"
    else
      ready=$((ready + 1))
    fi
    gh issue create -R "$REPO" --title "$(jq -r .title <<<"$line" | escape_html_comments)" \
      --body "$(jq -r .body <<<"$line" | escape_html_comments)" --label "$labels" >/dev/null
  done < "$LOGDIR/followups.jsonl"
}

# Circuit breaker for the Ollama worker (#708). Each give-up comment carries
# OLLAMA_FAIL_MARKER; each Ollama-built PR counts as a success.
OLLAMA_FAIL_MARKER='<!-- ollama-failed -->'

# ollama_events: "<epoch> ok|fail" lines for recent Ollama attempts.
ollama_events() {
  local since
  {
    gh pr list -R "$REPO" --state all --limit 100 --json createdAt,body \
      --jq '.[] | select(.body | test("Backend: ollama")) | "\(.createdAt) ok"' 2>/dev/null || true
    # No label filter: ollama-failed may be dropped once Claude takes over (#725);
    # the marker comment is the durable record.
    # Search by updated (a new comment bumps it) so recent failures are found
    # however many issues exist; the default order is by creation date.
    since=$(date -u -d "-${OLLAMA_LOOKBACK_DAYS:-7} days" +%Y-%m-%d 2>/dev/null || true)
    # If date -d failed, scan unbounded rather than send "updated:>=", which
    # gh would reject and "|| true" would hide (#856).
    gh issue list -R "$REPO" --state all --limit 300 ${since:+--search "updated:>=$since"} --json comments \
      --jq "[.[] | $(agent_comments_jq)"'select(.body | contains("'"$OLLAMA_FAIL_MARKER"'")) | "\(.createdAt) fail"] | .[]' 2>/dev/null || true
  } | while read -r ts kind; do
    e=$(date -d "$ts" +%s 2>/dev/null) && echo "$e $kind"
  done
}

# ollama_paused [events-file]: succeeds (Ollama should stand down) when the last
# OLLAMA_BREAKER_N (3) attempts all failed and the newest failure is under
# OLLAMA_PAUSE_HOURS (4) old. Reads events from stdin-free file or ollama_events.
ollama_paused() {
  local n=${OLLAMA_BREAKER_N:-3} hours=${OLLAMA_PAUSE_HOURS:-4} ev last now
  if [ -n "${1:-}" ]; then ev=$(sort -n "$1"); else ev=$(ollama_events | sort -n); fi
  last=$(tail -n "$n" <<<"$ev")
  [ "$(grep -c . <<<"$last")" -ge "$n" ] || return 1
  [ "$(grep -c ' fail$' <<<"$last")" -eq "$n" ] || return 1
  now=${NOW:-$(date +%s)}
  [ $(( now - $(tail -n 1 <<<"$last" | cut -d' ' -f1) )) -lt $(( hours * 3600 )) ]
}

# Filter: defuse HTML comment openers in model-written text posted under the
# agent account, so it can't carry a hidden marker that trusted-author filters
# accept. The backslash matters: a bare & in a sed replacement is the match.
escape_html_comments() { sed -e 's/<!--/\&lt;!--/g'; }

give_up() {
  local issue=$1 why=$2 logf=${3:-}
  local body="Agent run ${GITHUB_RUN_ID:-local} stopped: $why"
  [ "${GIVE_UP_LABEL:-}" = ollama-failed ] && body+=" (model ${OLLAMA_MODEL:-?}, context ${OLLAMA_CONTEXT:-65536}, timeout ${MODEL_TIMEOUT:-$MODEL_TIMEOUT_DEFAULT}s)"$'\n'"$OLLAMA_FAIL_MARKER"
  [ -n "$logf" ] && [ -f "$logf" ] && body+=$'\n\n<details><summary>log tail</summary>\n\n```\n'"$(tail -n 30 "$logf" | tail -c 6000 | escape_html_comments)"$'\n```\n</details>'
  gh issue comment "$issue" -R "$REPO" --body "$body" >/dev/null
  gh api -X DELETE "repos/$REPO/issues/$issue/labels/agent:in-progress" >/dev/null 2>&1 || true
  if [ "${GIVE_UP_LABEL:-agent:needs-help}" = ollama-failed ]; then
    # The local model couldn't do it: hand it to a Claude worker, not a human.
    gh api -X POST "repos/$REPO/issues/$issue/labels" -f "labels[]=ollama-failed" >/dev/null
  else
    gh api -X POST "repos/$REPO/issues/$issue/labels" -f "labels[]=agent:needs-help" >/dev/null
  fi
  git checkout -q main
}


# Prompt section for models that file follow-ups: the builder has no GitHub
# token, and title matching alone lets reworded duplicates through.
stuck_issues_section() {
  local list label
  list=$(for label in agent:needs-help needs-human; do
    gh issue list -R "$REPO" --state open --label "$label" --limit 200 --json number,title --jq '.[] | "#\(.number) \(.title)"' 2>/dev/null || true
  done | sort -u)
  echo "## Open needs-help and needs-human issues"
  echo "Before filing a follow-up, check this list: never file an ask one of these already covers, even reworded."
  echo "Work needing real hardware, repo admin settings or homelab configuration must carry a \"human: yes\" line."
  echo "${list:-(none listed)}"
}

secrets_present() {
  if [ -z "${GH_TOKEN:-}" ] || [ -z "${CLAUDE_CODE_OAUTH_TOKEN:-}" ]; then
    log "AGENT_GH_TOKEN / CLAUDE_CODE_OAUTH_TOKEN secrets not set; nothing to do"
    return 1
  fi
}

# Login of the agent account (the AGENT_GH_TOKEN user). Hidden markers in PR
# comments are only trusted when written by this account, so anyone else able
# to comment can't forge a review or no-verdict marker. Prints nothing (and
# fails) if it can't be determined or looks odd; callers then match no comments.
# If the account is a GitHub App, the API reports `name[bot]` while gh may show
# its comment authors as `app/name`; agent_comments_jq accepts both of those
# forms (never the bare `name`, which could be a different human account).
agent_login() {
  local l="${AGENT_LOGIN:-}"
  [ -n "$l" ] || l=$(gh api user --jq .login 2>/dev/null) || true
  [[ "$l" =~ ^(app/)?[A-Za-z0-9][A-Za-z0-9-]*(\[bot\])?$ ]] || return 1
  AGENT_LOGIN=$l; printf '%s' "$l"
}
# owner_login: the agent account's login for --author filters. This repo is
# public, so issues and comments from anyone else never reach a model or count
# as work. Fails closed: an impossible login matches nothing.
owner_login() { agent_login || printf 'no-such-login-'; }
# jq prefix selecting only the agent's comments (fails closed: matches nothing).
agent_comments_jq() {
  local l; l=$(agent_login) || l='!no-login!'
  local alt=$l
  case $l in
    app/*) alt="${l#app/}[bot]" ;;
    *'[bot]') alt="app/${l%\[bot\]}" ;;
  esac
  printf '.comments[] | select(.author.login == "%s" or .author.login == "%s") | ' "$l" "$alt"
}

# Latest review marker on a PR: prints "<sha> <verdict>" or nothing.
last_review() {
  gh pr view "$1" -R "$REPO" --json comments \
    --jq "[$(agent_comments_jq)"'.body | select(startswith("**Review (")) | capture("<!-- circle-review sha=(?<s>[0-9a-f]+) verdict=(?<v>[a-z]+) -->")] | last | select(. != null) | "\(.s) \(.v)"'
}

# Number of change requests a PR has received.
change_requests() {
  gh pr view "$1" -R "$REPO" --json comments \
    --jq "[$(agent_comments_jq)"'.body | select(startswith("**Review (") and test("<!-- circle-review sha=[0-9a-f]+ verdict=changes -->"))] | length'
}

# Label changes one at a time: gh fails the whole edit if a removed label is absent.
pr_label() {  # pr_label <pr> +add -remove ...
  # REST issue-label endpoints: `gh pr edit` fails under fine-grained PATs
  # (it queries classic project cards), which silently dropped labels.
  local pr=$1 l err; shift
  for l in "$@"; do
    case "$l" in
      +*) err=$(gh api -X POST "repos/$REPO/issues/$pr/labels" -f "labels[]=${l#+}" 2>&1 >/dev/null) \
            || log "could not add ${l#+} to #$pr: $err" ;;
      -*) gh api -X DELETE "repos/$REPO/issues/$pr/labels/${l#-}" >/dev/null 2>&1 || true ;;
    esac
  done
}

# claim_issue <issue>: record on the issue which Actions run is working on it
# (a run-name can't: the issue is picked after the run starts). Prints the
# comment's id. Local runs have no run id and record "local".
claim_issue() {
  local run=${GITHUB_RUN_ID:-local} url
  url=$(gh issue comment "$1" -R "$REPO" --body "Agent run $run started work on this issue."$'\n'"<!-- circle-claim run=$run -->") || return 1
  printf '%s' "${url##*issuecomment-}"
}

# stale_in_progress <now-iso> <minutes> <runs-json> [prs-json]: reads `gh issue list --json
# number,updatedAt,comments` on stdin; prints numbers of issues whose updatedAt
# is older than <minutes> and that no run may still own. An issue with a claim
# (claim_issue) is owned only while the latest claiming run is in progress. An
# issue without a usable one (none, local, or 100+ comments, where the list may
# be truncated) is owned by any in-progress run that started before the cutoff.
# In-progress runs older than <max-minutes> (5th arg, default
# AGENT_RUN_MAX_MINUTES or 180: the job timeout plus slack) are zombies and are
# ignored. Issues with an open PR (head branch agent/issue-N, or body "Closes
# #N"; prs-json is `gh pr list --json headRefName,body`) are never selected:
# they keep the label on purpose.
stale_in_progress() {
  local now=$1 mins=$2 runs=$3 prs=${4:-[]} maxrun=${5:-${AGENT_RUN_MAX_MINUTES:-180}} issues blocked
  issues=$(cat)
  blocked=$(jq -nr --arg now "$now" --argjson mins "$mins" --argjson max "$maxrun" --argjson runs "$runs" --argjson issues "$issues" '
    def ts: sub("\\.[0-9]+Z$"; "Z") | fromdateiso8601;
    ($now | ts) as $n
    | [$runs[]? | select(.status == "in_progress") | select((.createdAt | ts) >= ($n - $max * 60))] as $live
    | ([$live[] | select((.createdAt | ts) < ($n - $mins * 60))] | length > 0) as $old
    | [$issues[] | . as $i
       | (if (.comments | length) >= 100 then null
          else [(.comments //= []) | '"$(agent_comments_jq)"'.body | capture("<!-- circle-claim run=(?<r>[0-9a-z]+) -->") | .r] | last end) as $claim
       | select(if $claim == null or $claim == "local" then $old
                else any($live[]; (.databaseId | tostring) == $claim) end)
       | $i.number]' | jq -c .)
  if [ "$blocked" != "[]" ]; then
    log "stale_in_progress: in-progress Agent run(s) may own $blocked; those issues are not reaped"
  fi
  jq -r --arg now "$now" --argjson mins "$mins" --argjson prs "$prs" --argjson blocked "$blocked" '
    def ts: sub("\\.[0-9]+Z$"; "Z") | fromdateiso8601;
    (($now | ts) - ($mins * 60)) as $cut
    | .[] | select((.updatedAt | ts) < $cut) | .number as $n
      | select(($blocked | index($n)) | not)
      | select(any($prs[]?; (.headRefName == "agent/issue-\($n)")
          or ((.body // "") | test("(?i)closes #\($n)([^0-9]|$)"))) | not)
      | $n' <<<"$issues"
}

# reap_in_progress: backstop for runs killed before they could clear
# agent:in-progress (cancelled, timed out, runner lost). Called from agent.sh
# and product.sh (slot 0); agent.yml timeout-minutes (90) bounds how long a
# wedged run can suppress reaping. revise() sets no label, so needs no trap.
reap_in_progress() {
  local mins=${AGENT_REAP_MINUTES:-90} runs prs n errf err
  # gh's stderr goes to a file: a warning on success must not end up in the JSON.
  errf=$(mktemp) || { log "reap_in_progress: mktemp failed, reaping nothing"; return 0; }
  # Actions API: the PAT has no Actions access, so this call alone uses CI_TOKEN.
  runs=$(GH_TOKEN="${CI_TOKEN:-$GH_TOKEN}" gh run list -R "$REPO" --workflow agent.yml --limit 50 --json status,createdAt,databaseId 2>"$errf") \
    || { err=$(<"$errf"); rm -f "$errf"; log "reap_in_progress: run list failed, reaping nothing: ${err:0:200}"; return 0; }
  # If open PRs can't be listed, reap nothing: we can't tell which issues have one.
  prs=$(gh pr list -R "$REPO" --state open --limit 200 --json headRefName,body 2>"$errf") \
    || { err=$(<"$errf"); rm -f "$errf"; log "reap_in_progress: PR list failed, reaping nothing: ${err:0:200}"; return 0; }
  rm -f "$errf"
  # A full page may hide an open PR: fail closed rather than reap its issue.
  if [ "$(jq length <<<"$prs")" -ge 200 ]; then
    log "reap_in_progress: open PR list hit the 200 limit; reaping nothing"
    return 0
  fi
  for n in $(gh issue list -R "$REPO" --state open --label agent:in-progress --limit 200 --json number,updatedAt,comments 2>/dev/null \
      | stale_in_progress "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$mins" "$runs" "$prs"); do
    log "reaping stale agent:in-progress on #$n"
    gh api -X DELETE "repos/$REPO/issues/$n/labels/agent:in-progress" >/dev/null 2>&1 || true
  done
}
