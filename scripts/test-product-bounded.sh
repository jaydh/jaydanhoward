#!/usr/bin/env bash
# Every run_model call in product.sh must be wrapped in bounded_timeout.
set -euo pipefail
cd "$(dirname "$0")"
bad=$(grep -n 'run_model ' product.sh | grep -v 'MODEL_TIMEOUT=\$(bounded_timeout) run_model' || true)
if [ -n "$bad" ]; then echo "unbounded run_model in product.sh:"; echo "$bad"; exit 1; fi
echo ok
