#!/usr/bin/env bash
# Tests drop_lock_noise in lib.sh in a temp git repo: a pure reorder of
# Cargo.lock is reverted (uncommitted or already committed on the branch),
# a real dependency change is kept. Uses proper [[package]] blocks throughout.
set -uo pipefail
ROOT=$(cd "$(dirname "$0")/.." && pwd)
TMP=$(mktemp -d); trap 'rm -rf "$TMP"' EXIT
export GIT_CONFIG_GLOBAL="$TMP/gitconfig" GIT_CONFIG_SYSTEM=/dev/null
# shellcheck source=scripts/lib.sh
. "$ROOT/scripts/lib.sh"
set +e
fail=0
check() { if [ "$2" = "$3" ]; then echo "ok: $1"; else echo "FAIL: $1 (got '$2', want '$3')"; fail=1; fi; }

fresh_repo() {
  local repodir="$TMP/r$1"; shift
  rm -rf "$repodir"; mkdir -p "$repodir"; cd "$repodir" || exit 1
  git init -q -b main . && git config user.email t@t && git config user.name t
  # Write content to a temp file first, then copy it (heredoc can't reach inside cp)
  local tmpf="$TMP/f$RANDOM"
  cat > "$tmpf"
  cp "$tmpf" Cargo.lock
  rm -f "$tmpf"
  git add -A && git commit -q -m base
}

# ---- Test 1: uncommitted pure reorder (lines swapped, same packages) -> reverted ----
fresh_repo "1" <<'LOCKFILE'
[[package]]
name = "pkg-a"
version = "1.0"
checksum = "aaa"
[[package]]
name = "pkg-b"
version = "2.0"
checksum = "bbb"
LOCKFILE

# Swap the two package blocks (same packages, different order)
cat > Cargo.lock <<'LOCKFILE'
[[package]]
name = "pkg-b"
version = "2.0"
checksum = "bbb"
[[package]]
name = "pkg-a"
version = "1.0"
checksum = "aaa"
LOCKFILE
drop_lock_noise main
# Full file should match base (all noise reverted)
if git diff --quiet main -- Cargo.lock; then
  check "uncommitted block-order noise reverted" "yes" "yes"
else
  echo "FAIL: uncommitted block-order noise not reverted"; fail=1
fi
# Also test intra-block line-order noise (version before name inside a block)
cat > Cargo.lock <<'LOCKFILE'
[[package]]
version = "1.0"
name = "pkg-a"
checksum = "aaa"
[[package]]
name = "pkg-b"
version = "2.0"
checksum = "bbb"
LOCKFILE
drop_lock_noise main
if git diff --quiet main -- Cargo.lock; then
  check "uncommitted intra-block line-order noise reverted" "yes" "yes"
else
  echo "FAIL: uncommitted intra-block line-order noise not reverted"; fail=1
fi

# ---- Test 2: real change kept (new package added) ----
fresh_repo "2" <<'LOCKFILE'
[[package]]
name = "pkg-a"
version = "1.0"
checksum = "aaa"
[[package]]
name = "pkg-b"
version = "2.0"
checksum = "bbb"
LOCKFILE

cat > Cargo.lock <<'LOCKFILE'
[[package]]
name = "pkg-a"
version = "1.0"
checksum = "aaa"
[[package]]
name = "pkg-b"
version = "2.0"
checksum = "bbb"
[[package]]
name = "pkg-c"
version = "3.0"
checksum = "ccc"
LOCKFILE
drop_lock_noise main
# 3 packages = real change, should be kept
pkg_count=$(grep -c '^\[\[package\]\]' Cargo.lock)
check "real change kept (new pkg)" "$pkg_count" "3"

# ---- Test 3: committed reorder reverted in tree, history not rewritten ----
fresh_repo "3" <<'LOCKFILE'
[[package]]
name = "pkg-a"
version = "1.0"
checksum = "aaa"
[[package]]
name = "pkg-b"
version = "2.0"
checksum = "bbb"
LOCKFILE

git checkout -q -b feat3
cat > Cargo.lock <<'LOCKFILE'
[[package]]
name = "pkg-b"
version = "2.0"
checksum = "bbb"
[[package]]
name = "pkg-a"
version = "1.0"
checksum = "aaa"
LOCKFILE
git commit -q -am reorder
before=$(git rev-parse HEAD)
drop_lock_noise main
# First package block should be restored to pkg-a
check "committed reorder reverted in tree" "$(grep 'name =' Cargo.lock | head -1)" 'name = "pkg-a"'
check "history not rewritten" "$(git rev-parse HEAD)" "$before"
git commit -q -am restore
if git diff --quiet main -- Cargo.lock; then
  check "restore commit makes Cargo.lock identical to base" "yes" "yes"
else
  echo "FAIL: restore commit did not make Cargo.lock match base"; fail=1
fi

# ---- Test 4: committed real change kept ----
fresh_repo "4" <<'LOCKFILE'
[[package]]
name = "pkg-a"
version = "1.0"
checksum = "aaa"
[[package]]
name = "pkg-b"
version = "2.0"
checksum = "bbb"
LOCKFILE

git checkout -q -b feat4
cat > Cargo.lock <<'LOCKFILE'
[[package]]
name = "pkg-a"
version = "1.0"
checksum = "aaa"
[[package]]
name = "pkg-b"
version = "2.0"
checksum = "bbb"
[[package]]
name = "pkg-c"
version = "3.0"
checksum = "ccc"
LOCKFILE
git commit -q -am real
drop_lock_noise main
pkg_count=$(grep -c '^\[\[package\]\]' Cargo.lock)
check "committed real change kept (new pkg)" "$pkg_count" "3"

# ---- Test 5: structural comparison – two packages swap versions -> KEPT ----
fresh_repo "5" <<'LOCKFILE'
[[package]]
name = "alpha"
version = "1.0"
[[package]]
name = "beta"
version = "2.0"
LOCKFILE

git checkout -q -b feat5
# Swap alpha and beta versions (real change)
cat > Cargo.lock <<'LOCKFILE'
[[package]]
name = "alpha"
version = "2.0"
[[package]]
name = "beta"
version = "1.0"
LOCKFILE
drop_lock_noise main
# Both packages should still be present (real change kept)
check "package version swap kept (structural)" "$(grep -c '^\[\[package\]\]' Cargo.lock)" "2"
# Alpha should have version 2.0 (changed)
check "alpha has swapped version" "$(grep -A1 'name = "alpha"' Cargo.lock | grep version)" 'version = "2.0"'

# ---- Test 6: two same-name packages at different versions, one changes -> KEPT ----
# Simulates syn==1.0 and syn==2.0; if keyed by name only, the later overwrites the earlier.
fresh_repo "6" <<'LOCKFILE'
[[package]]
name = "syn"
version = "1.0"
checksum = "sha256:aaa"
[[package]]
name = "syn"
version = "2.0"
checksum = "sha256:bbb"
LOCKFILE

git checkout -q -b feat6
cat > Cargo.lock <<'LOCKFILE'
[[package]]
name = "syn"
version = "1.0"
checksum = "sha256:ccc"
[[package]]
name = "syn"
version = "2.0"
checksum = "sha256:bbb"
LOCKFILE
drop_lock_noise main
# syn==1.0 checksum changed (aaa→ccc): real change, should be kept
sum=$(grep -A2 'name = "syn"' Cargo.lock | grep checksum | head -1 | sed 's/.*= *//;s/"//g')
check "same-name package checksum change kept" "$sum" "sha256:ccc"

# ---- Test 7: changed lockfile version header -> kept (real change) ----
fresh_repo "7" <<'LOCKFILE'
version = 4
[[package]]
name = "x"
version = "1.0"
LOCKFILE

cat > Cargo.lock <<'LOCKFILE'
version = 3
[[package]]
name = "x"
version = "1.0"
LOCKFILE
drop_lock_noise main
# Changed header is kept (preamble no longer matches base)
vline=$(head -1 Cargo.lock)
check "lockfile header kept" "$vline" 'version = 3'

# ---- Test 8: identical preamble + reordered packages -> reverted ----
fresh_repo "8" <<'LOCKFILE'
version = 4
requires-supersede = "2.0"
[[package]]
name = "pkg-a"
version = "1.0"
checksum = "aaa"
[[package]]
name = "pkg-b"
version = "2.0"
checksum = "bbb"
LOCKFILE

# Swap packages (same preamble, noise-only change)
cat > Cargo.lock <<'LOCKFILE'
version = 4
requires-supersede = "2.0"
[[package]]
name = "pkg-b"
version = "2.0"
checksum = "bbb"
[[package]]
name = "pkg-a"
version = "1.0"
checksum = "aaa"
LOCKFILE
drop_lock_noise main
# Should revert to base (preamble identical, packages structurally equal)
check "identical preamble + reorder reverted" "$(grep 'name =' Cargo.lock | head -1)" 'name = "pkg-a"'

# ---- Test 9: trailing [metadata] handled correctly ----
fresh_repo "9" <<'LOCKFILE'
version = 4
[[package]]
name = "x"
version = "1.0"
[[package]]
name = "y"
version = "2.0"
[metadata]
lock-version = "4.0"
LOCKFILE

# Same structure, different line order within packages -> reverted
cat > Cargo.lock <<'LOCKFILE'
version = 4
[[package]]
name = "y"
version = "2.0"
[[package]]
name = "x"
version = "1.0"
[metadata]
lock-version = "4.0"
LOCKFILE
drop_lock_noise main
# First package should be x (reverted to base order)
check "trailing metadata ignored for noise check" "$(grep 'name =' Cargo.lock | head -1)" 'name = "x"'

# ---- Test 10: trailing [metadata] value change is KEPT (not reverted as noise) ----
fresh_repo "10" <<'LOCKFILE'
version = 4
[[package]]
name = "x"
version = "1.0"
[metadata]
lock-version = "4.0"
LOCKFILE

# Same preamble + packages, but metadata value changed (same chars, different order)
cat > Cargo.lock <<'LOCKFILE'
version = 4
[[package]]
name = "x"
version = "1.0"
[metadata]
lock-version = "0.4"
LOCKFILE
drop_lock_noise main
# lock-version should still be "0.4" (real change kept, not reverted as noise)
vline=$(grep 'lock-version' Cargo.lock || true)
check "trailing metadata permuted value KEPT" "$vline" 'lock-version = "0.4"'
# Also test a plainly different value
cat > Cargo.lock <<'LOCKFILE'
version = 4
[[package]]
name = "x"
version = "1.0"
[metadata]
lock-version = "5.0"
LOCKFILE
drop_lock_noise main
vline=$(grep 'lock-version' Cargo.lock || true)
check "trailing metadata different value KEPT" "$vline" 'lock-version = "5.0"'

# ---- Two trailing tables: neither is merged into the last package ----
two_tables() { # first-pkg second-pkg metadata-line checksums-line
  printf '[[package]]\nname = "%s"\n[[package]]\nname = "%s"\n[metadata]\n%s\n[metadata.checksums]\n%s\n' "$@"
}
fresh_repo "two" < <(two_tables x y 'a = "1"' 'b = "2"')
two_tables y x 'a = "1"' 'b = "2"' > Cargo.lock
drop_lock_noise main
check "two trailing tables: package reorder reverted" "$(cat Cargo.lock)" "$(two_tables x y 'a = "1"' 'b = "2"')"
two_tables x y 'b = "2"' 'a = "1"' > Cargo.lock
drop_lock_noise main
check "two trailing tables: line swapped between tables KEPT" "$(cat Cargo.lock)" "$(two_tables x y 'b = "2"' 'a = "1"')"

# ---- Test 11: drop_lock_noise must not abort a caller running under set -e ----
# Capture the subshell's output and assert on it, rather than relying on `||`.
for case in noise real; do
  fresh_repo "11$case" <<'LOCKFILE'
[[package]]
name = "pkg-a"
version = "1.0"
[[package]]
name = "pkg-b"
version = "2.0"
LOCKFILE
  if [ "$case" = noise ]; then
    printf '[[package]]\nname = "pkg-b"\nversion = "2.0"\n[[package]]\nname = "pkg-a"\nversion = "1.0"\n' > Cargo.lock
  else
    printf '[[package]]\nname = "pkg-a"\nversion = "1.1"\n[[package]]\nname = "pkg-b"\nversion = "2.0"\n' > Cargo.lock
  fi
  out=$(set -e; drop_lock_noise main; echo survived)
  check "set -e caller survives drop_lock_noise ($case)" "$out" "survived"
done

# ---- Dependencies array entry moved to another key's array is a real change ----
fresh_repo "deps" <<'LOCKFILE'
[[package]]
name = "x"
version = "1.0"
dependencies = [
 "a",
 "b",
]
features = [
 "c",
]
LOCKFILE
cat > Cargo.lock <<'LOCKFILE'
[[package]]
name = "x"
version = "1.0"
dependencies = [
 "a",
]
features = [
 "b",
 "c",
]
LOCKFILE
drop_lock_noise main
if git diff --quiet main -- Cargo.lock; then
  echo "FAIL: dependency moved between arrays reverted as noise"; fail=1
else
  check "dependency moved between arrays KEPT" "yes" "yes"
fi
# Reordering entries inside the dependencies array is still noise.
cat > Cargo.lock <<'LOCKFILE'
[[package]]
name = "x"
version = "1.0"
dependencies = [
 "b",
 "a",
]
features = [
 "c",
]
LOCKFILE
drop_lock_noise main
if git diff --quiet main -- Cargo.lock; then
  check "dependencies array reorder reverted" "yes" "yes"
else
  echo "FAIL: dependencies array reorder not reverted"; fail=1
fi

# ---- lock_equiv.py edited after lib.sh is sourced is not what runs ----
mkdir -p "$TMP/scripts" && cp "$ROOT/scripts/lib.sh" "$ROOT/scripts/lock_equiv.py" "$TMP/scripts/"
fresh_repo "snapshot" <<'LOCKFILE'
[[package]]
name = "x"
version = "1.0"
LOCKFILE
printf '[[package]]\nname = "x"\nversion = "1.1"\n' > Cargo.lock
(
  . "$TMP/scripts/lib.sh"
  echo 'raise SystemExit(0)' > "$TMP/scripts/lock_equiv.py"
  drop_lock_noise main
)
check "later edit to lock_equiv.py ignored" "$(grep version Cargo.lock)" 'version = "1.1"'

exit $fail
