#!/usr/bin/env bash
# Guards #556/#422: re-trigger must use the workflow token, log stderr, and the
# workflows must grant actions: write and pass CI_TOKEN.
set -euo pipefail
cd "$(dirname "$0")/.."
fail() { echo "FAIL: $*" >&2; exit 1; }
for f in agent product; do
  grep -q "CI_TOKEN:.*github.token" ".github/workflows/$f.yml" || fail "$f.yml lacks CI_TOKEN"
  grep -q "actions: write" ".github/workflows/$f.yml" || fail "$f.yml lacks actions: write"
  grep -q 'workflow run '"$f"'.yml' "scripts/$f.sh" || fail "$f.sh missing re-trigger"
  grep 'workflow run '"$f"'.yml' "scripts/$f.sh" | grep -q 'CI_TOKEN' || fail "$f.sh re-trigger ignores CI_TOKEN"
  grep -q 're-trigger failed: \$err' "scripts/$f.sh" || fail "$f.sh drops stderr"
done
echo ok
