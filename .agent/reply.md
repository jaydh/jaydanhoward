All points are addressed. Please use the text below to replace the old CLS figure in the PR description.

**Changes**
- Removed the 640px nav block.
- At 320px the first row did wrap (on main too, in every font). It is now a two-column grid, with a slightly smaller logo and tighter button padding below 360px.
- Added `code { overflow-wrap: anywhere }`: a long source path made the page scroll sideways at 320 and 360px, on main too.
- The test now asserts the compact layout, checks only the logo and buttons plus document overflow, and uses `monospace, monospace` so Chromium doesn't shrink the font size.
- The fallback faces are kept. Their vertical overrides still work out to 102.5%, and header height matched Plex with the DejaVu, Liberation and Roboto fallbacks. I did not re-measure the `size-adjust` average widths.

**CLS, current main → this branch**
Local headless Chromium, static `index.html` (no WASM or live data), web font delayed 1.5s, 823px tall. This is not a Lighthouse run.

| Installed fallback | 320px | 360px | 412px |
|---|---|---|---|
| DejaVu only | 0.063 → 0.063 | 0.198 → 0.002 | 0.136 → 0.012 |
| + Liberation | 0.052 → 0.054 | 0.001 → 0.001 | 0.004 → 0.004 |
| + Roboto | 0.063 → 0.064 | 0.198 → 0.069 | 0.136 → 0.013 |

CLS is not 0 yet. The header no longer moves; the remaining shift comes from the About paragraphs wrapping differently in the fallback font.

**Verification**
- The required cargo fmt, clippy and test checks pass.
- `tests/fonts.spec.ts` passes at all three widths with each font set. Against main it fails at two of the three widths.
- Not run: the rest of the Playwright suite, and this test against the real server with hydration and live data.
