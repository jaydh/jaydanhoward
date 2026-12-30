#!/usr/bin/env bash
# Tests the follow-up dedupe normalisation: similar titles dropped, distinct kept.
set -euo pipefail
d=$(mktemp -d); trap 'rm -rf "$d"' EXIT
here=$(cd "$(dirname "$0")" && pwd)
cat > "$d/f.md" <<'EOF'
## Fix: requeue marker check is robust
body one
## Add retry to the store flush path
body two
risk: low
## Document the paper key format
body three
## Document the paper key format
duplicate within the same file
## Verify restore on a Proxmox host
needs hardware
Human: yes
EOF
printf '%s\n' 'Ops: requeue marker check is robust!' 'Unrelated open PR' > "$d/open.txt"
out=$(python3 -I "$here/followups_filter.py" "$d/f.md" 7 "$d/open.txt")
titles=$(jq -r .title <<<"$out")
fail() { echo "FAIL: $1" >&2; exit 1; }
grep -qxF 'Fix: requeue marker check is robust' <<<"$titles" && fail "similar title kept"
grep -qxF 'Add retry to the store flush path' <<<"$titles" || fail "distinct title dropped"
[ "$(grep -cxF 'Document the paper key format' <<<"$titles")" = 1 ] || fail "in-file duplicate not collapsed"
[ "$(jq -r 'select(.title|startswith("Add retry")).low' <<<"$out")" = true ] || fail "risk:low lost"
[ "$(jq -r 'select(.title|startswith("Verify restore")).human' <<<"$out")" = true ] || fail "human: yes lost"
[ "$(jq -r 'select(.title|startswith("Add retry")).human' <<<"$out")" = false ] || fail "human set without the line"
# file_followups: a human follow-up is needs-human, never agent:ready.
(
  export LOGDIR="$d/logs" GH_TOKEN=x GITHUB_REPOSITORY=o/r HOME="$d" GIT_CONFIG_GLOBAL="$d/gitconfig"
  # shellcheck source=scripts/lib.sh
  . "$here/lib.sh"
  gh() {
    [ "$1 $2" = "issue create" ] || return 0
    local title=
    while [ $# -gt 0 ]; do
      case $1 in --title) title=$2 ;; --label) echo "$title|$2" >> "$d/created" ;; esac
      shift
    done
  }
  mkdir "$d/.agent"; cp "$d/f.md" "$d/.agent/followups.md"
  cd "$d" && file_followups 7
)
grep -qxF 'Verify restore on a Proxmox host|needs-human,agent' "$d/created" || fail "human follow-up labels: $(cat "$d/created")"
grep -qxF 'Add retry to the store flush path|agent:ready,agent,risk:low' "$d/created" || fail "normal follow-up labels"
grep -q 'Follow-up from #7' <<<"$out" || fail "origin note missing"
echo "ok"
