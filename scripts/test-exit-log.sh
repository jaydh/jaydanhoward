#!/usr/bin/env bash
# An idle main in agent.sh/product.sh exits 0 and logs the elapsed line (#759).
set -uo pipefail
ROOT=$(cd "$(dirname "$0")/.." && pwd)
cd "$ROOT"
fail=0
for s in agent product; do
  out=$(env -u GH_TOKEN -u GITHUB_TOKEN AGENT_SKIP=1 bash -c "set -euo pipefail; . scripts/$s.sh; main" 2>&1); rc=$?
  if [ $rc -eq 0 ] && grep -q 'exit after [0-9]*s' <<<"$out"; then echo "ok: $s"; else echo "FAIL: $s rc=$rc: $out"; fail=1; fi
done
exit $fail
