# The "== failure summary" of a failed ci.yml step (scripts/ci-run.sh), in log
# order: compiler and clippy errors, rustfmt diffs, failing test names and panic
# messages, and the test scripts' FAIL lines. Rust prints a panic's message on
# the lines after "panicked at", so those are kept too.
{ gsub(/\033\[[0-9;]*m/, ""); sub(/\r$/, "") }
/panicked at/ { print; n = 6; d = 0; next }
n > 0 && (/^$/ || /^note: / || /^---- /) { n = 0 }
n > 0 { print; n--; next }
# A diagnostic runs to the next blank line; the limit stops a log line that only
# looks like one from taking everything after it.
d > 0 && (/^$/ || /^(warning|test)[: ]/ || /^---- / || /^ +(Compiling|Checking|Running|Finished) /) { d = 0 }
/^error(\[E[0-9]+\])?: / { print; d = 40; next }
d > 0 { print; d--; next }
/^Diff in / { print; diff = 1; next }
diff && /^[ +-]/ { print; next }
{ diff = 0 }
/^---- |^failures:|^    [a-z_0-9:]+$|FAILED|^FAIL[: ]|error: .* target/ { print }
