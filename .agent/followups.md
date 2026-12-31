## Stop the About text rewrapping when the web font loads on phones
Goal: performance (CLS 0) and visual fidelity (no layout shift while fonts load).

After the header fix for #53, the About paragraphs can still wrap to a different number of lines in the fallback font than in Plex. Measured locally on static index.html with the font delayed 1.5s: CLS 0.063 at 320px, and 0.069 at 360px with the Roboto fallback.

Measure the result with the same delayed-font layout-shift check or the Lighthouse report.

risk: low
