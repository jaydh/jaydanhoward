#!/usr/bin/env bash
# run_model must not leak workflow tokens (incl. CI_TOKEN) to the model, and
# must pass it the job's cargo caps (#1132).
set -uo pipefail
ROOT=$(cd "$(dirname "$0")/.." && pwd)
TMP=$(mktemp -d); trap 'rm -rf "$TMP"' EXIT
mkdir -p "$TMP/bin"
cat > "$TMP/bin/claude" <<'STUB'
#!/usr/bin/env bash
echo "GH=${GH_TOKEN-} GITHUB=${GITHUB_TOKEN-} CI=${CI_TOKEN-} JOBS=${CARGO_BUILD_JOBS-} THREADS=${RUST_TEST_THREADS-}"
STUB
chmod +x "$TMP/bin/claude"
export PATH="$TMP/bin:$PATH" GH_TOKEN=a GITHUB_TOKEN=b CI_TOKEN=c MAX_TURNS=1
export OLLAMA_URL=http://localhost OLLAMA_MODEL=m
export CARGO_BUILD_JOBS=4 RUST_TEST_THREADS=4
# shellcheck source=scripts/lib.sh
. "$ROOT/scripts/lib.sh"
fail=0
echo hi > "$TMP/prompt"
for be in claude ollama; do
  run_model "$be" "$TMP/prompt" "$TMP/$be.log"
  if [ "$(cat "$TMP/$be.log")" = "GH= GITHUB= CI= JOBS=4 THREADS=4" ]; then echo "ok: $be"; else echo "FAIL: $be: $(cat "$TMP/$be.log")"; fail=1; fi
done
exit $fail
