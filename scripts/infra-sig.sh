# Runner-infrastructure failure signatures: a run that matches died from the
# runner, not the code. Sourced by rerun-infra.sh and product.sh; needs REPO
# and a CI_GH function (gh with the Actions token).
source "$(dirname "${BASH_SOURCE[0]}")/job-logs.sh"

# failed_logs <run-id>: the run's failed-job logs or, if --log-failed shows
# nothing, the per-job logs or annotations. A lost runner can leave a partial log
# with the message only in the annotations, so they are added when the log
# matches no signature (#1113).
failed_logs() {
  local out
  out=$(CI_GH run view "$1" -R "$REPO" --log-failed </dev/null 2>/dev/null)
  [ -n "$out" ] || out=$(job_logs "$1" cat)
  printf '%s\n' "$out"
  infra_signature "$out" >/dev/null || job_logs "$1" ''
}

# infra_signature <log>: print the name of the signature the log matches. Fails
# if none does, or if the log also has a real test or compile failure.
infra_signature() {
  local text
  # Cargo's colour codes would split 'error: could not compile'.
  text=$(sed 's/\x1b\[[0-9;]*m//g' <<<"$1")
  # Here-strings, not pipes: grep -q exiting early would fail a pipe (pipefail).
  # ' ... FAILED' catches a test that failed before a kill cut off the result line.
  ! grep -qE 'test result: FAILED|error: could not compile|test .+ \.\.\. FAILED' <<<"$text" || return 1
  if grep -qF 'exec stream lost' <<<"$text"; then
    echo 'exec stream lost'   # the container hook lost its exec stream (#734)
  elif grep -qF 'Converting circular structure to JSON' <<<"$text" && grep -qF 'ClientRequest' <<<"$text"; then
    # The container hook crashed serialising its own error (#1114). Its
    # 'Executing the custom container implementation failed' line alone is not
    # matched: ordinary step failures can print that too.
    echo 'circular JSON (ClientRequest)'
  elif grep -qE 'command terminated with non-zero exit code.*exit code 137|Process completed with exit code 137' <<<"$text"; then
    echo 'exit code 137'      # the job was killed (#1132, #1175)
  elif grep -qF 'context deadline exceeded' <<<"$text" \
      && grep -qF 'Executing the custom container implementation failed' <<<"$text"; then
    echo 'context deadline exceeded'   # the container hook timed out (#1175)
  else
    return 1
  fi
}

# killed_test_binary <log>: the test binary that was running when the log was
# cut off (cargo's last 'Running' or 'Doc-tests' line with no result after it).
# Empty if none, e.g. when the kill hit a compile.
killed_test_binary() {
  sed 's/\x1b\[[0-9;]*m//g' <<<"$1" | awk '
    match($0, / Running .*\/deps\/[A-Za-z0-9_-]+-[0-9a-f]+\)/) {
      b = substr($0, RSTART, RLENGTH); sub(/.*\/deps\//, "", b); sub(/-[0-9a-f]+\)$/, "", b); next }
    match($0, / Doc-tests [A-Za-z0-9_-]+/) { b = "doc:" substr($0, RSTART + 11, RLENGTH - 11); next }
    /test result: / { b = "" }
    END { print b }'
}
