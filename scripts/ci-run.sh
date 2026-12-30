#!/usr/bin/env bash
# Runs a ci.yml step and, if it fails, prints "== failure summary" after it:
# the block scripts/product.sh sends back to the builder, which can't read the
# log. It holds what failure-summary.awk picks out, else the end of the output.
#
# Usage: scripts/ci-run.sh command [args...]
log=$(mktemp) || exec "$@"
"$@" 2>&1 | tee "$log"
status=${PIPESTATUS[0]}
if [ "$status" -ne 0 ]; then
  echo "== failure summary"
  summary=$(awk -f "$(dirname "$0")/failure-summary.awk" "$log")
  # e2e-restic.sh ends with long daemon log tails; the error is before them.
  [ -n "$summary" ] || summary=$(awk '/^=== tail of /{exit} {print}' "$log" \
    | tail -n 30 | cut -c 1-300 | tail -c 1800)
  printf '%s\n' "$summary"
fi
rm -f "$log"
exit "$status"
