# CLAUDE.md

This file provides guidance to Claude Code (claude.ai/code) when working with code in this repository.

## Project Overview

Personal website monorepo for jaydanhoward.com, built on **Foster**: server-owned state
machines with a generic WASM client that patches the DOM via `fx-*` attributes and
server-sent events. The Foster framework itself (`foster-core`, `foster-server`,
`foster-client`) lives in a separate repo, https://github.com/jaydh/foster, and is pulled
in as a git dependency pinned to a specific rev in `foster-server/Cargo.toml`.

- **foster-server/**: the actual application — axum server, all routes/pages, static
  assets, SQL migrations, Dockerfile. This is what gets built and deployed.
- **foster/pkg/**: build output directory for the compiled `foster-client` WASM/JS
  bundle (gitignored, produced by `wasm-pack` — see Dockerfile and CI).
- **widgets/**: Cargo workspace of browser widgets in Rust (Game of Life,
  pathfinding, satellite globe — WebGL2), each built by `widgets/build.sh`
  with `wasm-pack --target web` into `foster-server/static/widgets/<name>/`
  (gitignored) and lazy-loaded by Foster's `fx-widget` attribute when it nears
  the viewport. `widgets/common` holds shared GL/DOM/canvas-nav helpers.
- **lighthouse/**: standalone Lighthouse CI helper image (Chromium + Node), unrelated to
  the Foster/Rust build — plain Dockerfile, not part of the Cargo workspace.
- **security-audit/**: standalone `cargo-audit` CronJob image, plain Dockerfile.

There is no Bazel, no Leptos, and no WASM-hydration-of-Rust-components model in this
repo anymore — that stack was fully migrated off and removed.

## Build Commands

### Development
```bash
cd foster-server
cargo run
```

The server expects the `foster-client` WASM bundle at `../foster/pkg` (relative to
`foster-server/`, i.e. repo-root `foster/pkg/`), and the widget bundles at
`foster-server/static/widgets/` (`./widgets/build.sh`). Build the client with:
```bash
# from a checkout of https://github.com/jaydh/foster, at the rev pinned in
# foster-server/Cargo.toml:
cd crates/foster-client && wasm-pack build --target web --out-dir pkg
cp -r pkg/. <this-repo>/foster/pkg/
```

### Tests
```bash
# Rust unit/integration tests
cd foster-server && cargo test

# Playwright end-to-end tests (against a running server, see playwright.config.ts)
npm install
npx playwright test
```

### Production Build
```bash
# from repo root — the Dockerfile does NOT build any WASM: foster/pkg and
# foster-server/static/widgets must already be built (see above)
docker build -f foster-server/Dockerfile -t jaydanhoward .
```

The WASM is kept out of the per-arch image builds on purpose: wasm-bindgen
output differs per build, and amd64/arm64 replicas serving different JS/WASM
pairs breaks hydration. CI builds it once (integration-test job) and passes
the same files to both image jobs as the `wasm-bundle` artifact.

CI (`.github/workflows/ci.yml`, workflow name "CI") builds and pushes this image
(amd64 only) to Harbor on every push to `main`, with buildx's remote driver on the
homelab's rootless BuildKit (the runners have no Docker daemon). The Dockerfile uses
cargo-chef so the dependency layer survives source changes.

## Architecture

**Entry point**: `foster-server/src/main.rs` wires up the axum router, Postgres pool,
migrations, and all feature modules.

**Feature modules** (`foster-server/src/`): each file is a largely self-contained
feature — routes, state machine, and any background tasks:
- `cluster.rs` / `cluster_view.rs` — homelab k8s cluster stats panel
  (Prometheus + kube API) and its display model
- `conjunction.rs` — satellite conjunction screening (SGP4/TCA)
- `satellites.rs` — TLE-backed 3D satellite globe (WebGL2 client, TLE cache in Postgres)
- `visitors.rs` — geo-IP visitor logging/map
- `visitor_review.rs` — local-LLM (Ollama) verdicts on visitor sessions that
  override `visitors.is_bot`, abuse blocks (only with probe evidence) served
  a 403 page with an appeal form, ntfy notifications with Unblock buttons
- `lighthouse.rs` — Lighthouse report ingest/display endpoint
- `security_audit.rs` — `cargo-audit` report ingest (stored, not shown on the site)
- `ingest.rs` — internal-only upload port (8002) for the Lighthouse and
  security-audit CronJobs; auth is each job's projected ServiceAccount token
  checked by TokenReview (no shared secret). Not on the public port.
- `photography.rs`, `request_trace.rs`, `site_middleware.rs`, `prometheus_client.rs` —
  supporting features/middleware

**Static assets**: `foster-server/static/` — `index.html` (the Foster template for
every section; no per-feature JS — UI is `fx-*` markup plus Rust widgets), fonts,
favicon. Served directly by axum (`tower-http::services::fs`).

**Where UI state lives**: per-visitor UI (theme, dropdown, lightbox, tabs,
scroll-spy) is `.local()` Foster machines that run in the browser; global data
(cluster stats, conjunction job, satellite sim controls) is `.shared()` machines
fed from the server via `Foster::feed`; per-request data (request trace) uses
`Foster::request_event`. WebGL sims are `widgets/` crates mounted via `fx-widget`.

**Migrations**: `foster-server/migrations/` — sqlx migrations, run automatically at
startup via `sqlx::migrate!()`.

**Foster framework conventions** (see [[foster_client_gotchas]] in memory for gotchas):
- The server owns state for server and `.shared()` machines (pushed over one
  multiplexed SSE stream); `.local()` machines run in the WASM client. Either way
  the client only patches the DOM from `fx-*`/`data-fx-*` attributes — there's no
  client-side component tree.
- Wrapping `fx-for` items in extra markup breaks `data-fx-item` lookups.
- Pages using SSE can hang Playwright's `networkidle` wait — use explicit
  selectors/events instead.

## Deployment

Deployed on self-hosted k8s (homelab repo, jaydh/homelab) via
Flux CD. Postgres via CNPG in the `service` namespace
(`jaydanhoward-postgres-rw:5432/jaydanhoward`). Image pulled from Harbor
(`harbor.home.local`), tag tracked via Flux image automation.

## Development Notes

- `foster-server/Cargo.toml` pins the Foster framework rev (`foster-core`,
  `foster-server` deps as `git = "https://github.com/jaydh/foster", rev = "..."`).
  Bumping Foster means bumping this rev — it's the single source of truth; CI greps
  it out of `Cargo.toml` to build the matching `foster-client`.
- `foster-server/rust-toolchain.toml` pins stable Rust for this crate. CI additionally
  sets `RUSTUP_TOOLCHAIN=stable` as an env var everywhere, since some steps run outside
  `foster-server/`'s directory and rustup would otherwise walk up to nothing (no stray
  toolchain file at repo root anymore, but this is left in place defensively).

## Rules

- Read `docs/GOALS.md`. Every change serves one of its goals (performance, visual
  fidelity, more Rust) and says in the PR how the result was measured. No speculative
  features, sections or pages.
- Before committing, all of these must pass (`loop_checks` in `.github/loop/config.sh`):
  in `foster-server/`:
  `cargo fmt --check && cargo clippy --all-targets --locked -- -D warnings && cargo test --locked`,
  then in `widgets/`:
  `cargo fmt --all --check && cargo clippy --workspace --all-targets --target wasm32-unknown-unknown --locked -- -D warnings`.
  CI also runs the Playwright suite against a real server; add or update a Playwright
  test (`tests/`) for any visible behavior you change.
- No new JavaScript or TypeScript outside `tests/` and `playwright.config.ts`.
- No `unsafe`. No `unwrap()`/`expect()` outside tests, except on truly impossible states
  (comment why).
- Keep dependencies minimal, especially in `widgets/` (they ship to every visitor). A new
  crate needs a one-line justification in the PR body, and widget changes state the
  before/after `.wasm` size.
- Don't change the Foster framework (jaydh/foster) or bump its rev: file the need as a
  `human: yes` follow-up.
- Merges deploy to production. Never weaken the ingest port's auth (`ingest.rs`), and
  never make abuse blocking (`visitor_review.rs`) easier to trigger.
- Workflows run only on the homelab runners (`arc-runner-set-k8s`). Never use
  GitHub-hosted runners (`ubuntu-latest` and the like): they are billed. Every job needs
  a `container:` (the runners reject jobs without one); CI's Workflow Lint
  (`jaydh/ci/workflow-lint`) enforces this.
- Paths in `.github/protected-paths` (CI, image build, dependencies, migrations, auth,
  abuse blocking, request middleware, agent tooling) get a strict review and are called
  out in the daily digest. Keep those changes small and well described.
- PRs changing paths in `.github/human-review-paths` (migrations, ingest auth and the
  merge gate itself) wait for the human: they merge only after CI, review and the human's
  `human:approved` label. Never add or ask a script to add that label, and never weaken
  the gate (`.github/loop/`, the loop workflows, the gate files). Keep such PRs small and don't mix them with unrelated
  work.
- At most 50 workable `agent:ready` issues are queued; further follow-ups are filed as
  `agent:backlog` and promoted as the queue drains. That is expected, not a failure.
- In automated runs, run commands (cargo, tests) in the foreground and read their output
  directly. Never start them in the background and poll or sleep-wait for output.

## Autonomous workflow

The loop scripts are shared with jaydh/circle and live in jaydh/ci (`loop/scripts/`),
pinned by commit in `.github/workflows/{agent,product,ops}.yml`; `#N` references in
their comments are circle issues. Builders can't change them: a problem with the
scripts themselves is filed `human: yes`. This repo's own part is
`.github/loop/config.sh` (identity, `loop_checks`, prompt wording, the Lighthouse
measurements). The repo is
public, so the loops act only on issues and comments by the owner's account (which the
loops also use): anyone else's never reach a model or count as work.

An ops loop (`ops.sh`, every 2 hours) reviews the last 6 hours of Actions and
agent activity and files `ops` issues for problems with the pipeline itself; builders
fix them like any other issue.

- **Builder** (`agent.sh`): one Claude worker, plus an Ollama worker for
  `risk:low` issues (if it fails, the issue gets `ollama-failed` and Claude takes it).
  It first revises its PRs labeled `changes-requested`, then implements `agent:ready`
  issues (oldest first; issues whose `Depends on #N` lines name open issues wait).
  While 15 or more agent PRs are open (`AGENT_MAX_OPEN_PRS`), it only revises.
- **Product/review** (`product.sh`, Claude only): reviews each new PR commit
  and either approves (`agent:approved`, merged once CI is green) or requests specific
  changes. Roughly hourly, and whenever nothing is ready, it grooms the backlog against
  `docs/GOALS.md` and the live Lighthouse report. Once a day it posts a digest on the
  pinned "Project status" issue; the human steers by commenting there.

The loops run the model and `checks()` as a second user, `sandbox`, in its own clone
(jaydh/ci `loop/scripts/lib.sh`, "Sandbox"). Only commits and `.agent/`
files come back. In the loop scripts, run anything that touches model-written content
with `work`, never in the script's own repository.

When you are the builder:

- Do the issue, then commit on the current branch with a clear message. Don't push or
  open PRs: the script does that.
- If the issue is too big for one PR, implement a coherent slice and describe the
  remaining work as follow-ups.
- To file follow-up issues, write them to `.agent/followups.md`, one per `## Title`
  section, with the body below it. Add `Depends on #N` lines when one must merge first.
  Add a line `risk: low` only if it touches no protected path. Work that needs repo
  admin settings, homelab configuration, a Foster framework change or the owner's taste
  must have a line `human: yes`: it is filed as `needs-human` for the owner and no
  builder takes it. Before filing, check the open `agent:needs-help` and `needs-human`
  issues and don't file the same ask again, even reworded. The script turns them into
  issues and doesn't commit the file.
- When revising after review, address every required change. If you disagree with one,
  explain why in `.agent/reply.md` instead.
- If you're blocked (the goal is unclear, a decision is needed), write the question to
  `.agent/blocked.md` and stop. The script posts it on the issue for the human.

When you are the reviewer: never modify code; write `.agent/review.json` as instructed.
Block only on what must change before merge; put nice-to-haves in follow-ups.
