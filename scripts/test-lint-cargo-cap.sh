#!/usr/bin/env bash
# lint-workflows.py rejects a cargo job that lost its parallelism cap (#1132).
set -uo pipefail
ROOT=$(cd "$(dirname "$0")/.." && pwd)
TMP=$(mktemp -d); trap 'rm -rf "$TMP"' EXIT
mkdir -p "$TMP/.github/workflows"
fail=0
# lint <job env lines> <step run> [step env line]
lint() {
  cat > "$TMP/.github/workflows/x.yml" <<YML
jobs:
  j:
    runs-on: arc-runner-set-k8s-circle
    container: rust:1-trixie
    timeout-minutes: 5
    env: {$1}
    steps:
      - run: $2
        env: {${3-}}
YML
  (cd "$TMP" && python3 "$ROOT/scripts/lint-workflows.py" >/dev/null 2>&1)
}
expect() { # <pass|fail> <name> <lint args...>
  local want=$1 name=$2 got=pass; shift 2
  lint "$@" || got=fail
  if [ "$got" = "$want" ]; then echo "ok: $name"; else echo "FAIL: $name: lint did $got"; fail=1; fi
}
caps='CARGO_BUILD_JOBS: "4", RUST_TEST_THREADS: "4"'
expect pass "capped cargo job" "$caps" "cargo test --workspace"
expect fail "uncapped cargo job" "" "cargo test --workspace"
expect fail "no job cap" 'RUST_TEST_THREADS: "4"' "cargo build"
expect fail "no thread cap" 'CARGO_BUILD_JOBS: "4"' "cargo build"
expect fail "cap too high" 'CARGO_BUILD_JOBS: "24", RUST_TEST_THREADS: "4"' "cargo build"
expect fail "step overrides cap" "$caps" "cargo build" 'CARGO_BUILD_JOBS: "24"'
for s in agent product ops; do
  expect fail "uncapped $s.sh job" "" "scripts/$s.sh"
done
expect pass "cargo path is not a cargo command" "" "chown -R agent /usr/local/cargo /usr/local/rustup"
# The repo's own workflows pass.
if (cd "$ROOT" && python3 scripts/lint-workflows.py); then echo "ok: repo workflows"; else echo "FAIL: repo workflows"; fail=1; fi
exit $fail
