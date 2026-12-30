# Goals

What the agent loops (see CLAUDE.md, "Autonomous workflow") work toward on
jaydanhoward.com. The product loop files issues against these, the reviewer
judges PRs by them, and the daily digest reports progress on each. The owner
steers by editing this file or commenting on the pinned "Project status" issue.

Every change must serve at least one goal, say which, and say how the result
is measured. No goal asks for new sections, pages or features: an earlier
nightly loop that added speculative features was removed (jaydh/foster,
October 2026). Improve what is on the site. New content, a redesign or a new
section is the owner's call (`human: yes`).

## 1. Performance

The site should feel instant on a mid-range phone.

- Measured by the Lighthouse report the CronJob uploads to
  https://jaydanhoward.com/lighthouse.html (mobile form factor; the product
  loop pastes its scores, core metrics and losing audits into its prompts).
- Targets: performance ≥ 98, best practices 100, accessibility 100, SEO 100;
  Total Blocking Time < 150 ms; LCP < 1.5 s; CLS 0.
- Baseline (2026-12-30): performance 88-91, accessibility 98, best practices
  79, SEO 100; TBT 410 ms; FCP and LCP 1.9 s; 341 KiB transferred. Losing
  audits: heading order, console errors, deprecated APIs.
- Bytes matter: the WASM client, widget bundles, fonts and images. Widgets
  load lazily (`fx-widget`) and must stay that way; keep `opt-level = "z"`
  release builds and shrink what ships. State the before and after sizes in
  the PR.
- Server side: keep handlers off blocking I/O, keep SSE streams cheap, and
  cache what can be cached (static assets with long-lived immutable headers).

## 2. Visual fidelity

The site should look crafted, on every screen.

- WebGL widgets (`widgets/`): crisp at any devicePixelRatio, antialiased,
  smooth (no dropped frames on a mid-range phone; pause off-screen), correct
  on resize and orientation change, and readable in both themes.
- Layout and type: consistent spacing and type scale, no overflow or clipped
  text at 320 px wide, no layout shift while widgets, fonts or SSE data load,
  sensible empty and loading states for live data.
- Fix rendering defects before polishing; describe how it was checked (a
  Playwright test where one can catch it, screenshots in the PR otherwise).

## 3. More Rust

Client behavior lives in Rust.

- No new JavaScript or TypeScript in the site (Playwright tests excepted).
  Interactive UI is `fx-*` markup with Foster machines, or a `widgets/` crate.
- Move logic out of hand-written markup and into Rust where it makes the
  page simpler or faster, for example generating repetitive markup
  server-side or moving canvas work into a widget.
- Share code between widgets through `widgets/common` rather than copying it.
- The Foster framework itself is a separate repo (jaydh/foster), pinned by
  rev in `foster-server/Cargo.toml`. Builders don't change it: work that
  needs a Foster change is filed `human: yes`, saying what the site needs
  from the framework.

## Constraints

- Merges deploy to production through Flux, so every PR must keep the site
  working: CI's Playwright suite must pass, and changes the suite can't catch
  need a test that can.
- Don't regress one goal for another without saying so in the PR and the
  digest.
- Migrations run on the production database at startup and wait for the
  owner's approval (`.github/human-review-paths`); avoid them unless a goal
  needs one.
