"""Summarize the site's latest Lighthouse report for the product loop.

Reads the report page (https://jaydanhoward.com/lighthouse.html, the report
the Lighthouse CronJob uploads) on stdin and prints category scores, the core
metrics, and the audits that are losing points, as markdown. Prints a single
"unavailable" line instead of failing, so a site outage never stops grooming.

Usage: curl -s https://jaydanhoward.com/lighthouse.html | python3 -I .github/loop/site-metrics.py
"""

import json
import sys

MARKER = "window.__LIGHTHOUSE_JSON__ ="
METRICS = [
    "first-contentful-paint",
    "largest-contentful-paint",
    "total-blocking-time",
    "cumulative-layout-shift",
    "speed-index",
    "interactive",
    "total-byte-weight",
]
CATEGORIES = ["performance", "accessibility", "best-practices", "seo"]


def report(html):
    start = html.find(MARKER)
    if start < 0:
        return None
    try:
        obj, _ = json.JSONDecoder().raw_decode(html[start + len(MARKER):].lstrip())
    except ValueError:
        return None
    return obj if isinstance(obj, dict) else None


def main():
    r = report(sys.stdin.read())
    if r is None:
        print("- Lighthouse report unavailable")
        return
    cats, audits = r.get("categories", {}), r.get("audits", {})
    ff = r.get("configSettings", {}).get("formFactor", "?")
    print(f"Lighthouse ({ff}, {r.get('fetchTime', '?')}):")
    for c in CATEGORIES:
        s = cats.get(c, {}).get("score")
        print(f"- {c}: {'?' if s is None else round(s * 100)}")
    print("Core metrics:")
    for m in METRICS:
        a = audits.get(m)
        if a:
            print(f"- {m}: {a.get('displayValue', '?')} (score {a.get('score')})")
    # Audits losing points in a category, worst first: the concrete leads.
    losing = []
    for c in CATEGORIES:
        for ref in cats.get(c, {}).get("auditRefs", []):
            a = audits.get(ref.get("id"), {})
            s = a.get("score")
            if ref.get("weight", 0) > 0 and isinstance(s, (int, float)) and s < 0.9:
                losing.append((s, c, a.get("title", ref.get("id")), a.get("displayValue", "")))
    if losing:
        print("Audits losing points (score < 0.9):")
        for s, c, title, dv in sorted(losing)[:15]:
            print(f"- [{c}] {title}: score {s}{' (' + dv + ')' if dv else ''}")


if __name__ == "__main__":
    main()
