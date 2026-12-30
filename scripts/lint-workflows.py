#!/usr/bin/env python3
"""Fail if a workflow job on the homelab runners has no `container:` or no
`timeout-minutes:`, or runs cargo without capping its parallelism.

The ARC runners require a job container and reject such jobs at startup
("Jobs without a job container are forbidden on this runner").
"""
import glob
import re
import sys

import yaml

# Upper bound for a job's timeout-minutes; the longest legitimate job (agent) is 120.
MAX_TIMEOUT_MINUTES = 120

# Cargo defaults to one rustc job and test thread per CPU (24 on the runners),
# which gets jobs killed with exit 137 (#722, #1132).
CARGO_CAPS = ("CARGO_BUILD_JOBS", "RUST_TEST_THREADS")
MAX_CARGO_PARALLELISM = 4
# A cargo command (not a path such as /usr/local/cargo), or a loop script whose
# model runs cargo.
RUNS_CARGO = re.compile(r"(?<![\w/.-])cargo[ \t]+[+\-a-z]|scripts/(agent|product|ops)\.sh")


def capped(value):
    return str(value).isdigit() and 1 <= int(value) <= MAX_CARGO_PARALLELISM


bad = []
for path in sorted(glob.glob(".github/workflows/*.yml")):
    with open(path) as f:
        wf = yaml.safe_load(f) or {}
    for name, job in (wf.get("jobs") or {}).items():
        if "uses" in job:  # reusable workflow call
            continue
        if "arc-runner-set" in str(job.get("runs-on", "")) and not job.get("container"):
            bad.append(f"{path}: job '{name}' runs on the homelab runners without a 'container:'")
        # A hung job would hold a runner slot until GitHub's 6 h default (#762).
        if "arc-runner-set" in str(job.get("runs-on", "")) and "timeout-minutes" not in job:
            bad.append(f"{path}: job '{name}' has no 'timeout-minutes:'")
        t = job.get("timeout-minutes")
        if "arc-runner-set" in str(job.get("runs-on", "")) and isinstance(t, (int, float)) and t > MAX_TIMEOUT_MINUTES:
            bad.append(f"{path}: job '{name}' timeout-minutes {t} exceeds {MAX_TIMEOUT_MINUTES}")
        # `docker version` exits 1 when no daemon is reachable, even with a
        # client-only format; remote-builder jobs have none (#826).
        steps = job.get("steps") or []
        if any(RUNS_CARGO.search(str(step.get("run", ""))) for step in steps):
            env = {**(wf.get("env") or {}), **(job.get("env") or {})}
            for var in CARGO_CAPS:
                # A step's env overrides the job's, so check those too.
                overrides = [s["env"][var] for s in steps if var in (s.get("env") or {})]
                if not all(capped(v) for v in [env.get(var), *overrides]):
                    bad.append(f"{path}: job '{name}' runs cargo without {var} between 1 and {MAX_CARGO_PARALLELISM}")
        for step in steps:
            if re.search(r"^\s*docker version\b", str(step.get("run", "")), re.M):
                bad.append(f"{path}: job '{name}' runs 'docker version' (fails without a daemon; use 'docker --version')")
for line in bad:
    print(line, file=sys.stderr)
sys.exit(1 if bad else 0)
