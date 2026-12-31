## Satellite globe: LEO satellites vanish inside the Earth between polls
Goal: visual fidelity.

At the default 1.0h/s the simulation advances about an hour between two polls of `/api/satellites`, more than half a LEO orbit. `widgets/satellites` interpolates linearly (and extrapolates to 1.3x) between the two samples, so LEO points cut through the globe and are hidden by the depth test, then reappear. Seen with a synthetic TLE fixture (3000 satellites): screenshots seconds apart show the LEO shell present in some and entirely absent in others. Predates #42.

Done when LEO points stay at their orbital radius between samples at every speed (for example by interpolating along the arc, or not interpolating when the step is too large).

risk: low

## Layout: page is 780 px wide on a 320 px screen, and the nav fills the screen
Goal: visual fidelity.

At 320 px `document.documentElement.scrollWidth` is 780: long inline `<code>` elements in the section text don't wrap, so phones lay the page out zoomed out. The sticky nav also stacks into a column about 370 px tall, covering more than half of a 700 px viewport while scrolling (it hides most of the satellite globe).

Done when there is no horizontal overflow at 320 px (Playwright check) and the nav leaves most of the viewport to content.

risk: low
