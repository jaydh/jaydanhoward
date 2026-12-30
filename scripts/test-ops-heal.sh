#!/usr/bin/env bash
# Tests heal() from scripts/ops.sh with a stub gh: stalled workflows are
# re-enabled when disabled and dispatched; healthy ones are left alone.
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
fail() { echo "FAIL: $1" >&2; exit 1; }
tmp=$(mktemp -d); trap 'rm -rf "$tmp"' EXIT
mkdir "$tmp/bin"
cat > "$tmp/bin/gh" <<'S'
#!/usr/bin/env bash
echo "$*" >> "$STUB_LOG"
case "$1 $2" in
  "run list") echo "$STUB_RUNS" ;;
  "api repos/r/actions/workflows/agent.yml") echo disabled_inactivity ;;
  "api repos/r/actions/workflows/product.yml") echo active ;;
esac
S
chmod +x "$tmp/bin/gh"
# Extract heal() only; ops.sh runs main on source.
sed -n '/^health_runs() {/,/^}/p;/^heal() {/,/^}/p' "$here/ops.sh" > "$tmp/heal.sh"
run() {
  : > "$tmp/log"
  ( export PATH="$tmp/bin:$PATH" STUB_LOG="$tmp/log" STUB_RUNS="$1"
    WORK="$tmp/w"; mkdir -p "$WORK"; REPO=r; STALL_MIN=30
    CI_GH() { gh "$@"; }; log() { :; }
    source "$tmp/heal.sh"
    eval 'heal' ) 2>&1
}
now=$(date -u +%Y-%m-%dT%H:%M:%SZ)
old=2020-01-01T00:00:00Z
sed -i "s#\$(dirname \"\$0\")/ops-health.sh#$here/ops-health.sh#" "$tmp/heal.sh"
run "[{\"workflowName\":\"Agent\",\"status\":\"completed\",\"createdAt\":\"$old\"},{\"workflowName\":\"Product\",\"status\":\"completed\",\"createdAt\":\"$now\"}]" >/dev/null
grep -q 'run list.*--workflow agent.yml' "$tmp/log" && grep -q 'run list.*--workflow product.yml' "$tmp/log" || fail "health runs not queried per workflow"
grep -q 'workflow enable agent.yml' "$tmp/log" || fail "agent not enabled"
grep -q 'workflow run agent.yml' "$tmp/log" || fail "agent not dispatched"
grep -q 'workflow run product.yml' "$tmp/log" && fail "healthy product dispatched"
grep -q 'enabled it' "$tmp/w/heal.md" || fail "heal.md: $(cat "$tmp/w/heal.md")"
run "[{\"workflowName\":\"Agent\",\"status\":\"completed\",\"createdAt\":\"$now\"},{\"workflowName\":\"Product\",\"status\":\"completed\",\"createdAt\":\"$now\"}]" >/dev/null
grep -q 'workflow run' "$tmp/log" && fail "dispatched when healthy"
# A run already queued or in progress: not a stall, so nothing is touched.
run "[{\"workflowName\":\"Agent\",\"status\":\"completed\",\"createdAt\":\"$old\"},{\"workflowName\":\"Agent\",\"status\":\"queued\",\"createdAt\":\"$old\"},{\"workflowName\":\"Product\",\"status\":\"completed\",\"createdAt\":\"$now\"}]" >/dev/null
grep -q 'workflow run' "$tmp/log" && fail "dispatched despite queued run"
[ ! -s "$tmp/w/heal.md" ] || fail "healed despite queued run: $(cat "$tmp/w/heal.md")"
run "[{\"workflowName\":\"Agent\",\"status\":\"in_progress\",\"createdAt\":\"$old\"},{\"workflowName\":\"Product\",\"status\":\"completed\",\"createdAt\":\"$now\"}]" >/dev/null
grep -q 'actions/workflows\|workflow run' "$tmp/log" && fail "healed despite in-progress run"
# Failing API: real error is reported, not 'unknown', and a human is told.
sed -i 's#echo disabled_inactivity#[ -z "${STUB_FAIL:-}" ] \&\& echo disabled_inactivity || { echo "HTTP ${STUB_FAIL}: nope"; exit 1; }#' "$tmp/bin/gh"
sed -i 's#^  "run list"#  "workflow run") [ -z "${STUB_FAIL:-}" ] || { echo "HTTP ${STUB_FAIL}: nope"; exit 1; } ;;\n  "run list"#' "$tmp/bin/gh"
STUB_FAIL=500 run "[{\"workflowName\":\"Agent\",\"status\":\"completed\",\"createdAt\":\"$old\"},{\"workflowName\":\"Product\",\"status\":\"completed\",\"createdAt\":\"$now\"}]" >/dev/null
grep -q 'could not read workflow state: HTTP 500' "$tmp/w/heal.md" || fail "no state error: $(cat "$tmp/w/heal.md")"
grep -q 'HUMAN ACTION NEEDED' "$tmp/w/heal.md" || fail "no human note"
cp "$tmp/w/heal.md" "$tmp/heal-failed.md"
# 403 on the state call: the workflow is skipped, not treated as disabled, and
# a human is told.
STUB_FAIL=403 run "[{\"workflowName\":\"Agent\",\"status\":\"completed\",\"createdAt\":\"$old\"},{\"workflowName\":\"Product\",\"status\":\"completed\",\"createdAt\":\"$now\"}]" >/dev/null
grep -q 'skipped agent.yml' "$tmp/w/heal.md" || fail "no 403 skip note: $(cat "$tmp/w/heal.md")"
grep -q 'unknown' "$tmp/w/heal.md" && fail "403 misreported: $(cat "$tmp/w/heal.md")"
grep -q '^- HUMAN ACTION NEEDED: ops cannot restart agent.yml;' "$tmp/w/heal.md" || fail "no human note on 403: $(cat "$tmp/w/heal.md")"
grep -q 'workflow enable\|workflow run' "$tmp/log" && fail "tried to heal after 403"
cp "$tmp/heal-failed.md" "$tmp/w/heal.md"
# file_human_issues: files once, dedupes against an open issue with the same title.
sed -n '/^file_human_issues() {/,/^}/p' "$here/ops.sh" > "$tmp/fh.sh"
cat > "$tmp/bin/gh" <<'S'
#!/usr/bin/env bash
echo "$*" >> "$STUB_LOG"
if [ "$1 $2" = "issue list" ]; then [ -z "${STUB_LISTFAIL:-}" ] || exit 1; echo "$STUB_OPEN"; fi
exit 0
S
fh() {
  : > "$tmp/log"
  ( export PATH="$tmp/bin:$PATH" STUB_LOG="$tmp/log" STUB_OPEN="$1"
    WORK="$tmp/w"; REPO=r; log() { :; }
    source "$tmp/fh.sh"; file_human_issues )
}
fh ""
grep -q 'issue create.*agent.yml cannot be restarted' "$tmp/log" || fail "human issue not filed"
fh "ops: agent.yml cannot be restarted automatically (human action needed)"
grep -q 'issue create' "$tmp/log" && fail "duplicate human issue filed"
# A failed list call must not file (it would duplicate an open issue).
STUB_LISTFAIL=1 fh ""
grep -q 'issue create' "$tmp/log" && fail "filed despite failed issue list"
# health_runs: a wedged run older than the 20 newest is returned only by the
# --status in_progress query, and a recent run is returned by both queries. The
# old one must reach LONGRUN and the overlap must be counted once.
cat > "$tmp/bin/gh" <<'S'
#!/usr/bin/env bash
run() { echo "{\"databaseId\":$1,\"workflowName\":\"Agent\",\"status\":\"in_progress\",\"createdAt\":\"$2\"}"; }
case "$*" in
  *"--workflow agent.yml --status in_progress"*) echo "[$(run 1 2026-01-01T00:00:00Z),$(run 2 2026-01-02T11:50:00Z)]" ;;
  *"--workflow agent.yml"*) echo "[$(run 2 2026-01-02T11:50:00Z)]" ;;
  *) echo '[]' ;;
esac
S
out=$(
  export PATH="$tmp/bin:$PATH"; REPO=r
  CI_GH() { gh "$@"; }
  source "$tmp/heal.sh"
  health_runs | "$here/ops-health.sh" 30 2026-01-02T12:00:00Z 240
)
[ "$(grep -c '^LONGRUN:' <<<"$out")" = 1 ] || fail "want one LONGRUN line: $out"
grep -q '^LONGRUN: oldest in-progress Agent run 1 ' <<<"$out" || fail "wedged run missed: $out"
grep -q '^last Agent run .*, 2 in progress$' <<<"$out" || fail "wrong in-progress count: $out"
echo ok
