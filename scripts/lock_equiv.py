#!/usr/bin/env python3
# usage: lock_equiv.py BASE_LOCK CURRENT_LOCK
# Exit 0 if the two Cargo.lock files differ only in line order, 1 otherwise.
# Used by drop_lock_noise in lib.sh.
import sys

def _canonical(block):
    'Canonical string of a block: key/value pairs, sorted; array items sorted.'
    # Parse key = value pairs (multi-line arrays collected as item lists) so
    # block order never matters and dependencies entries stay inside their
    # own array instead of mixing with other keys' lines.
    entries = []
    arr = None
    for raw in block:
        l = raw.rstrip()
        if arr is not None:
            if l.strip() == ']':
                entries.append((arr[0], 'ARRAY', tuple(sorted(arr[1]))))
                arr = None
            else:
                arr[1].append(l.strip())
        elif '=' in l and l.strip().endswith('[') and not l.lstrip().startswith('['):
            arr = (l.split('=', 1)[0].strip(), [])
        elif '=' in l and not l.lstrip().startswith('['):
            k, v = l.split('=', 1)
            entries.append((k.strip(), 'VALUE', v.strip()))
        else:
            entries.append(('', 'RAW', l))
    if arr is not None:
        entries.append((arr[0], 'OPEN', tuple(sorted(arr[1]))))
    return repr(sorted(entries)) + '\n'

def parse(text):
    'Return (preamble, pkgs, trailing): preamble, pkg blocks, trailing.'
    preamble = []
    pkgs = []
    trailing = []
    saw_pkg = False
    buf = []
    for line in text.splitlines(keepends=True):
        if line.strip() == '[[package]]':
            # Save anything accumulated so far.
            if buf:
                if not saw_pkg:
                    preamble = list(buf)  # content before first [[package]]
                else:
                    pkgs.append(_canonical(buf))
                buf = []
            saw_pkg = True
        else:
            buf.append(line)
    # Remaining buffer (trailing content after last [[package]], or entire
    # file if there were no packages at all).
    if buf:
        if not saw_pkg:
            preamble.extend(buf)
        else:
            # Everything from the first other table header (e.g. [metadata])
            # onward is trailing. Canonicalize each table on its own so
            # lines can't move between tables unnoticed.
            starts = [i for i, l in enumerate(buf) if l.startswith('[')]
            pkgs.append(_canonical(buf[:starts[0]] if starts else buf))
            for i, j in zip(starts, starts[1:] + [len(buf)]):
                trailing.append(_canonical(buf[i:j]))
    return preamble, sorted(pkgs), sorted(trailing)

def _cmp(preamble_a, pkgs_a, preamble_b, pkgs_b):
    'Return True if structurally equivalent (ignore line-order noise).'
    # Preamble (header lines before first package) must match exactly —
    # a changed lockfile version is a real change, not formatting noise.
    if preamble_a != preamble_b:
        return False
    return pkgs_a == pkgs_b

bp, pkgs_bp, trail_bp = parse(open(sys.argv[1]).read())
cp, pkgs_cp, trail_cp = parse(open(sys.argv[2]).read())
sys.exit(0 if _cmp(bp, pkgs_bp, cp, pkgs_cp) and trail_bp == trail_cp else 1)
