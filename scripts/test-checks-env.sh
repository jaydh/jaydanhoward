#!/usr/bin/env bash
# checks() runs model-written code: it must see no token, in its environment,
# through git credentials, or in an ancestor's /proc/<pid>/environ (#1042).
set -uo pipefail
ROOT=$(cd "$(dirname "$0")/.." && pwd)
TMP=$(mktemp -d); trap 'rm -rf "$TMP"' EXIT
mkdir -p "$TMP/bin" "$TMP/home" "$TMP/repo/foster-server" "$TMP/repo/widgets"
# Fails a process chain: records every ancestor (from pid $1 up) whose environ
# holds one of the fake tokens, and every pid it could read.
cat > "$TMP/bin/walk" <<'STUB'
#!/usr/bin/env bash
p=$1
while [ "${p:-0}" -gt 0 ]; do
  if env=$(tr '\0' '\n' 2>/dev/null < "/proc/$p/environ"); then
    echo "$p" >> "$SEEN.read"
    if grep -qE 'fake-(pat|gh|ci|claude)-token' <<<"$env"; then
      echo "$p $(tr '\0' ' ' < "/proc/$p/cmdline")" >> "$SEEN.leak"
    fi
  fi
  p=$(awk '/^PPid:/ { print $2 }' "/proc/$p/status")
done
STUB
# Stands in for both the linter and cargo (build scripts and tests).
cat > "$TMP/bin/cargo" <<'STUB'
#!/usr/bin/env bash
echo "GH=${GH_TOKEN-} GITHUB=${GITHUB_TOKEN-} CI=${CI_TOKEN-} CLAUDE=${CLAUDE_CODE_OAUTH_TOKEN-}" >> "$SEEN"
printf 'protocol=https\nhost=github.com\n\n' | git credential fill >> "$SEEN" 2>/dev/null
walk $$
exit 0
STUB
cp "$TMP/bin/cargo" "$TMP/bin/python3"
# gh and claude may hold their own token; the processes above gh must not.
cat > "$TMP/bin/gh" <<'STUB'
#!/usr/bin/env bash
echo "${GH_TOKEN-}" >> "$SEEN.gh"
walk "$PPID"
exit 1
STUB
cat > "$TMP/bin/claude" <<'STUB'
#!/usr/bin/env bash
echo "GH=${GH_TOKEN-} CI=${CI_TOKEN-} CLAUDE=${CLAUDE_CODE_OAUTH_TOKEN-}" >> "$SEEN.claude"
STUB
chmod +x "$TMP"/bin/*
# Keep lib.sh's git config writes and any real credentials out of the test.
export HOME="$TMP/home" GIT_CONFIG_NOSYSTEM=1 GIT_TERMINAL_PROMPT=0 SEEN="$TMP/seen" ROOT
export PATH="$TMP/bin:$PATH"
# No second user here; scripts/test-sandbox.sh covers the sandbox.
export AGENT_UNSANDBOXED=1
unset SANDBOX_USER
unset XDG_CONFIG_HOME GIT_ASKPASS SSH_ASKPASS GIT_CONFIG_COUNT
unset GH_TOKEN GITHUB_TOKEN CI_TOKEN CLAUDE_CODE_OAUTH_TOKEN
# The tokens are in the exec-time environment, as in the workflows.
with_tokens=(env GH_TOKEN=fake-pat-token GITHUB_TOKEN=fake-gh-token CI_TOKEN=fake-ci-token
  CLAUDE_CODE_OAUTH_TOKEN=fake-claude-token)
cd "$TMP/repo" && git init -q . || exit 1
mkdir .github && cp "$ROOT/.github/protected-paths" "$ROOT/.github/human-review-paths" .github/
fail=0
check() { if "${@:2}"; then echo "ok: $1"; else echo "FAIL: $1"; fail=1; fi; }
reset() { rm -f "$SEEN" "$SEEN".*; }

cat > "$TMP/driver.sh" <<'DRIVER'
. "$ROOT/scripts/lib.sh"
hide_tokens "$@"
echo "$$" > "$SEEN.driver"
echo "$*" > "$SEEN.args"
checks
echo "$GH_TOKEN $GITHUB_TOKEN $CI_TOKEN $CLAUDE_CODE_OAUTH_TOKEN" > "$SEEN.kept"
gh api x; GH_TOKEN="$CI_TOKEN" gh api x
echo hi > "$SEEN.prompt"; MAX_TURNS=1 run_model claude "$SEEN.prompt" "$SEEN.log"
printf 'protocol=https\nhost=github.com\n\n' | GH_TOKEN="$GH_TOKEN" command git credential fill > "$SEEN.filled" 2>/dev/null
DRIVER
reset
"${with_tokens[@]}" bash "$TMP/driver.sh" one "two words"
check "stubs ran" test "$(grep -c '^GH=' "$SEEN")" = 6
check "no token in the environment" test "$(grep '^GH=' "$SEEN" | sort -u)" = "GH= GITHUB= CI= CLAUDE="
check "no token through git" test "$(grep -c token "$SEEN")" = 0
check "walked up to the script" grep -qx "$(cat "$SEEN.driver")" "$SEEN.read"
check "no token in any ancestor's environ" test ! -s "$SEEN.leak"
check "arguments survive the re-exec" test "$(cat "$SEEN.args")" = "one two words"
check "tokens kept by the caller" test "$(cat "$SEEN.kept")" = "fake-pat-token fake-gh-token fake-ci-token fake-claude-token"
check "gh gets the PAT, or the caller's choice" test "$(cat "$SEEN.gh")" = $'fake-pat-token\nfake-ci-token'
check "claude gets only its own token" test "$(cat "$SEEN.claude")" = "GH= CI= CLAUDE=fake-claude-token"
# The script itself still authenticates, without the token landing on disk.
check "script's git uses GH_TOKEN" grep -qx 'password=fake-pat-token' "$SEEN.filled"
check "token not written to git config" test -z "$(grep -rl fake-pat-token "$TMP/repo/.git" "$HOME")"

# The real entry scripts hide the tokens too.
for s in agent product ops; do
  reset
  # timeout outside env, so no process above the script is given the tokens.
  AGENT_BACKEND=claude OLLAMA_URL=http://127.0.0.1:1 OLLAMA_MODEL=m \
    timeout 60 "${with_tokens[@]}" "$ROOT/scripts/$s.sh" >/dev/null 2>&1
  check "$s.sh calls gh with the PAT" grep -qx fake-pat-token "$SEEN.gh"
  check "$s.sh leaves no token in its environ" test ! -s "$SEEN.leak"
done

# Every checkout handed the PAT must not persist it.
for f in "$ROOT"/.github/workflows/*.yml; do
  pat=$(grep -cE '^ *token: .*AGENT_GH_TOKEN' "$f")
  off=$(grep -cE '^ *persist-credentials: false' "$f")
  check "$(basename "$f") does not persist the PAT" test "$off" -ge "$pat"
done
exit $fail
