## Stop the long code block overflowing the page at 320 and 360px

Goal: visual fidelity (no overflow or clipped text at 320 px wide).

Measured on `foster-server/static/index.html` served statically in headless Chromium: the document scrolls sideways by 84px at 320px and 44px at 360px, before and after #53. At 320px the element past the viewport edge is a `<code>` (right edge 398px).

Acceptance: `document.documentElement.scrollWidth <= clientWidth` at 320 and 360px, with a Playwright test.

risk: low

## Reduce the remaining font-swap shift in body text on phones

Goal: performance (CLS 0).

After #53 the header no longer moves, but words in the text below it can still move to another line when Plex replaces the fallback. Measured with the font delayed, mobile emulation, static page: with only DejaVu Sans installed (as in the Lighthouse image) CLS is 0.080 / 0.002 / 0.049 at 320 / 360 / 412px; with Roboto 0.086 / 0.002 / 0.002; with Liberation Sans 0.046 / 0.002 / 0.002. Changing the DejaVu face's `size-adjust` or adding a bold face did not remove the 412px shift.

Acceptance: CLS below 0.005 at all three widths without dropping Plex; check the live Lighthouse report after #53 deploys first.

risk: low
