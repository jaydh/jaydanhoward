#!/usr/bin/env bash
# Run as root by the Agent, Product and Ops workflows before they drop to the
# agent user: creates the user that runs model-written code (#1180; see
# "Sandbox" in scripts/lib.sh) and takes away what it could otherwise write,
# or read a token from.
# The script user may run commands as the sandbox user, not the reverse.
# scripts/lib.sh (sandbox_check) verifies the result before any model runs.
set -euo pipefail
SCRIPT_USER=${SCRIPT_USER:-agent}
SANDBOX_USER=${SANDBOX_USER:-sandbox}
SANDBOX_UID=${SANDBOX_UID:-1002}
SANDBOX_DIR=${SANDBOX_DIR:-/var/tmp/circle-sandbox}
CARGO_DIR=${CARGO_HOME:-/usr/local/cargo}
RUSTUP_DIR=${RUSTUP_HOME:-/usr/local/rustup}
WORKSPACE=${GITHUB_WORKSPACE:-$PWD}
RUNNER_ROOT=${RUNNER_ROOT:-/__w}

id "$SANDBOX_USER" >/dev/null 2>&1 || useradd -u "$SANDBOX_UID" -M -d "$SANDBOX_DIR/home" -s /bin/bash "$SANDBOX_USER"
printf 'Defaults:%s !use_pty\n%s ALL=(%s) NOPASSWD:SETENV: ALL\n' "$SCRIPT_USER" "$SCRIPT_USER" "$SANDBOX_USER" \
  > "/etc/sudoers.d/circle-$SANDBOX_USER"
chmod 0440 "/etc/sudoers.d/circle-$SANDBOX_USER"

# The script user's home holds its git config.
chmod 0700 "$(getent passwd "$SCRIPT_USER" | cut -d: -f6)"
# The rust image and the runner leave these world-writable. A toolchain or a
# directory above the checkout that the sandbox can change is one the scripts,
# or a later root step, might run.
chmod go-w "$RUNNER_ROOT" 2>/dev/null || true
for d in "$CARGO_DIR" "$RUSTUP_DIR" "$WORKSPACE" "$RUNNER_ROOT/_actions" "$RUNNER_ROOT/_temp" "$RUNNER_ROOT/_tool" /__e /github; do
  [ ! -e "$d" ] || chmod -R go-w "$d" 2>/dev/null || true
done
# The runner writes each step's env, tokens included, into 0644 scripts in
# _temp (/github holds mounts of parts of it). Closing the directories also
# covers files that later steps create. A failure here must stop the job.
for d in "$RUNNER_ROOT/_temp" /github; do
  [ ! -e "$d" ] || chmod go-rwx "$d"
done

# Downloaded crates stay where actions/cache saves them, owned by the sandbox.
mkdir -p "$CARGO_DIR/registry" "$CARGO_DIR/git"
chown -R "$SANDBOX_USER" "$CARGO_DIR/registry" "$CARGO_DIR/git"
mkdir -p "$SANDBOX_DIR"
chown "$SANDBOX_USER" "$SANDBOX_DIR"
chmod 0755 "$SANDBOX_DIR"
