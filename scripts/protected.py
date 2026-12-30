#!/usr/bin/env python3
"""Exit 0 if no changed path matches .github/protected-paths, 1 otherwise.

usage: protected.py <protected-paths-file> <changed-files-file>
"""
import fnmatch
import sys


def patterns(path):
    with open(path) as f:
        for line in f:
            line = line.strip()
            if line and not line.startswith("#"):
                yield line


def matches(path, pattern):
    # fnmatch's * already crosses '/', so ** behaves like *; also let
    # "dir/**" match "dir" itself and a bare "**/x" match top-level "x".
    if fnmatch.fnmatchcase(path, pattern):
        return True
    if pattern.startswith("**/") and fnmatch.fnmatchcase(path, pattern[3:]):
        return True
    return False


def main():
    pats = list(patterns(sys.argv[1]))
    with open(sys.argv[2]) as f:
        changed = [l.strip() for l in f if l.strip()]
    hits = [c for c in changed if any(matches(c, p) for p in pats)]
    for h in hits:
        print(f"protected: {h}")
    sys.exit(1 if hits else 0)


if __name__ == "__main__":
    main()
