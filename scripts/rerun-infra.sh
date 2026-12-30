#!/usr/bin/env bash
# Re-run CI/Docker runs that died from runner infrastructure, not code: the
# failed-job log or check-run annotations (see failed_logs in infra-sig.sh)
# match a signature there and show no test or compile failure. Only first attempts that finished within the last OPS_HOURS (6, the
# ops window) are looked at, so at most 1 retry per run and no stale re-runs.
# Prints one line per matched signature, for the ops report:
#   INFRA: <n> run(s) failed with '<signature>' (<ids>); re-ran <m> (<ids>)
# Env: REPO, CI_TOKEN/GH_TOKEN (as ops.sh). Failures to query are non-fatal.
# ops.sh sources this in a subshell, so those can stay unexported there.
set -uo pipefail
REPO=${REPO:?REPO required}
CI_GH() { GH_TOKEN="${CI_TOKEN:-${GH_TOKEN:-}}" gh "$@"; }
source "$(dirname "$0")/infra-sig.sh"
declare -A found=() reran=()
for f in ci.yml docker.yml; do
  runs=$(CI_GH run list -R "$REPO" --workflow "$f" --limit 20 --status failure --json databaseId,attempt,updatedAt) || continue
  # Filter before fetching logs: they are large, and retried or old runs are skipped.
  for id in $(jq -r --argjson h "${OPS_HOURS:-6}" '.[] | select((.attempt // 1) == 1 and (.updatedAt | fromdateiso8601) >= now - $h * 3600) | .databaseId' <<<"$runs" 2>/dev/null); do
    sig=$(infra_signature "$(failed_logs "$id")") || continue
    found[$sig]+="$id "
    CI_GH run rerun "$id" -R "$REPO" --failed >/dev/null 2>&1 && reran[$sig]+="$id "
  done
done
for sig in "${!found[@]}"; do
  read -ra f <<<"${found[$sig]}"
  read -ra r <<<"${reran[$sig]:-}"
  echo "INFRA: ${#f[@]} run(s) failed with '$sig' (${f[*]}); re-ran ${#r[@]}${r:+ (${r[*]})}"
done
exit 0
