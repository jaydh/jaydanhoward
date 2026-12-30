#!/usr/bin/env python3
# usage: followups_filter.py FOLLOWUPS.md ISSUE OPEN_TITLES.txt
# Prints one JSON line per follow-up not already covered by an open title.
import difflib, json, re, sys
text = open(sys.argv[1]).read()
def norm(t): return re.sub(r'[^a-z0-9]+', ' ', re.sub(r'^(agent|fix|add)\b:?', '', t.lower())).strip()
open_titles = [norm(t) for t in open(sys.argv[3]).read().splitlines() if t.strip()]
for m in re.finditer(r'^## (.+?)\n(.*?)(?=^## |\Z)', text, re.S | re.M):
    title, body = m.group(1).strip(), m.group(2).strip()
    n = norm(title)
    if any(difflib.SequenceMatcher(None, n, o).ratio() >= 0.8 for o in open_titles):
        continue
    open_titles.append(n)
    low = re.search(r'^risk:\s*low\s*$', body, re.M | re.I) is not None
    human = re.search(r'^human:\s*yes\s*$', body, re.M | re.I) is not None
    print(json.dumps({"title": title, "body": body + f"\n\nFollow-up from #{sys.argv[2]}.", "low": low, "human": human}))
