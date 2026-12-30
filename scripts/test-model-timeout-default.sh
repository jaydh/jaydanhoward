#!/usr/bin/env bash
# lib.sh's default model timeout must stay under each role's job timeout.
set -euo pipefail
cd "$(dirname "$0")"
fn=$(sed -n '/^default_model_timeout()/,/^}/p' lib.sh)
eval "$fn"
# Job-level (4-space indent) timeout-minutes of a workflow, in seconds.
job_limit() {
  local m
  m=$(grep -m1 -E '^    timeout-minutes: [0-9]+' "../.github/workflows/$1" | sed 's/.*: //')
  [ -n "$m" ] || { echo "no job timeout-minutes in $1" >&2; exit 1; }
  echo $((m * 60))
}
for pair in "product:$(job_limit product.yml)" "product-2:$(job_limit product.yml)" \
  "ops:$(job_limit ops.yml)" "builder:$(job_limit agent.yml)" "builder-1:$(job_limit agent.yml)" \
  "":$(job_limit agent.yml); do
  role=${pair%:*}; limit=${pair#*:}
  got=$(AGENT_ROLE=$role default_model_timeout)
  [ "$got" -lt $((limit - 90)) ] || { echo "role '$role': default $got too close to job limit $limit"; exit 1; }
done
if grep -n 'MODEL_TIMEOUT:-[0-9]' lib.sh; then echo "hardcoded MODEL_TIMEOUT default in lib.sh"; exit 1; fi
echo ok
