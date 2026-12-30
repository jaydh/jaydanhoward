# Per-job fallback for when `gh run view --log-failed` shows nothing, which it
# can do with exit 0 (#1004). Sourced by ops.sh and rerun-infra.sh; needs REPO
# and a CI_GH function (gh with the Actions token).

# job_logs <run-id> <filter> [jq-condition]: for each job of the run that did not
# succeed (or that matches the condition),
# print its filtered log, or its check-run annotations (which carry runner-lost
# messages) if the log is empty or can't be fetched. An empty <filter> prints the
# annotations only. Fetch errors are printed.
job_logs() {
  local id=$1 filter=$2 jobs job name raw out err
  local want=${3:-'.conclusion | IN("failure", "timed_out", "cancelled")'}
  err=$(mktemp) || return 0
  if ! jobs=$(CI_GH run view "$id" -R "$REPO" --json jobs \
      --jq ".jobs[] | select($want)"' | "\(.databaseId)\t\(.name)"' </dev/null 2>"$err"); then
    echo "(job list fetch failed: $(head -c 300 "$err"))"
    jobs=
  fi
  while IFS=$'\t' read -r job name; do
    [ -n "$job" ] || continue
    out=
    # On failure gh api prints the error body on stdout, so it is not filtered.
    if [ -n "$filter" ]; then
      if raw=$(CI_GH api "repos/$REPO/actions/jobs/$job/logs" </dev/null 2>"$err"); then
        out=$("$filter" <<<"$raw") || true
      else
        echo "(job $name: log fetch failed: $(head -c 300 "$err"))"
      fi
    fi
    if [ -n "$out" ]; then
      printf -- '--- job %s: log ---\n%s\n' "$name" "$out"
    elif raw=$(CI_GH api "repos/$REPO/check-runs/$job/annotations" \
        --jq '.[] | "\(.annotation_level): \(.message)"' </dev/null 2>"$err"); then
      [ -z "$raw" ] || printf -- '--- job %s: annotations ---\n%s\n' "$name" "$(head -c 2000 <<<"$raw")"
    else
      echo "(job $name: annotations fetch failed: $(head -c 300 "$err"))"
    fi
  done <<<"$jobs"
  rm -f "$err"
}
