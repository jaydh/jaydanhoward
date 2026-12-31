# shellcheck shell=bash
# Loop settings for jaydanhoward.com, sourced by the shared loop scripts
# (jaydh/ci, loop/scripts/lib.sh) from the checkout of main, never from a PR's
# tree. Every setting is described in jaydh/ci's loop/.github/loop/config.sh.
LOOP_REPO=jaydh/jaydanhoward
LOOP_BOT=site-agent
LOOP_PRODUCT=jaydanhoward.com
LOOP_DOC=docs/GOALS.md
LOOP_HUMAN_WORK="repo admin settings, homelab configuration, a change to the Foster
framework repo (jaydh/foster), or the owner's taste (a redesign, new section, or new content)"
LOOP_PROTECTED_SUMMARY="CI, the image build, the ingest port's auth, abuse blocking,
request middleware, dependencies or agent tooling"
LOOP_STRICT_FOCUS="Check for weakened auth on the ingest port, blocking or rate limiting
that could lock out real visitors, unbounded inputs from the public port, new
dependencies that bloat the client or pull in unaudited code,"
LOOP_REVIEW_JUDGE="the site deploys to production soon after this PR merges. Does it
fully do what the issue asks, move a goal in docs/GOALS.md forward without
regressing the others (Lighthouse scores and bytes shipped, visual quality, client
code in Rust), keep every section working for real visitors on mobile and desktop,
have meaningful tests, and avoid needless complexity or dependencies? Request
changes on speculative features no goal asks for."
LOOP_GROOM_BRIEF="Read docs/GOALS.md and skim the code. Given what has shipped, what is
open and the measurements below, decide the next most valuable work toward those goals"
LOOP_GROOM_EXTRA="Every issue names the goal it serves and how the result is measured (a
Lighthouse score or metric, bytes shipped, frame time, a rendering defect fixed).
Improve what is on the site; never add speculative features, sections or pages (an
earlier loop that did was removed)."
LOOP_DIGEST_SHIPPED="what visitors see or get now that they didn't before"
LOOP_DIGEST_EXTRA="- **Goals**: movement on each goal in docs/GOALS.md, with the measurements below"

# The CLAUDE.md gate; runs in the sandbox with $jobs = the cargo job cap. CI's
# Workflow Lint job covers the workflows.
loop_checks() {
  (cd foster-server && cargo fmt --check \
    && CARGO_BUILD_JOBS=$jobs cargo clippy --all-targets --locked -- -D warnings \
    && CARGO_BUILD_JOBS=$jobs timeout --kill-after=30 "${CHECKS_TEST_TIMEOUT:-1800}" \
      cargo test --locked -- --test-threads="${CHECKS_TEST_THREADS:-4}") \
  && (cd widgets && cargo fmt --all --check \
    && CARGO_BUILD_JOBS=$jobs cargo clippy --workspace --all-targets --target wasm32-unknown-unknown --locked -- -D warnings)
}

# The live site's latest Lighthouse report, summarized, for grooming and the
# digest. The parser is read now, from main. Never fails.
SITE_METRICS_PY=$(<"$(dirname "${BASH_SOURCE[0]}")/site-metrics.py")
loop_measurements() {
  curl -fsS -m 20 "${SITE_URL:-https://jaydanhoward.com}/lighthouse.html" 2>/dev/null \
    | python3 -I -c "$SITE_METRICS_PY" 2>/dev/null || echo "- Lighthouse report unavailable"
}
