import { test, expect, Page } from '@playwright/test';

// The web font swaps in after first paint. The header must not change height
// when it does (that moved all of main#about on phones), even when no
// metric-matched local fallback exists and the fallback is much wider or
// narrower than Plex.

async function headerGeometry(page: Page, fallback?: string) {
  if (fallback) await page.route('**/*.woff2', route => route.abort());
  await page.goto('/');
  if (fallback) await page.addStyleTag({ content: `body { font-family: ${fallback} !important; }` });
  await page.evaluate(() => document.fonts.ready);
  const geometry = await page.evaluate(() => {
    const box = (e: Element) => e.getBoundingClientRect();
    const logo = box(document.querySelector('.logo')!);
    const foot = box(document.querySelector('.nav-foot')!);
    const width = document.documentElement.clientWidth;
    return {
      navHeight: box(document.querySelector('nav')!).height,
      aboutTop: box(document.querySelector('main#about')!).top,
      plexLoaded: [...document.fonts].some(f => f.family.replace(/"/g, '') === 'IBM Plex Sans' && f.status === 'loaded'),
      // Logo beside the buttons, not above them or under them.
      oneTopRow: foot.top < logo.bottom && logo.top < foot.bottom && logo.right <= foot.left,
      linkRows: new Set([...document.querySelectorAll('.nav-links > a')].map(a => Math.round(box(a).top))).size,
      // The links scroll sideways, so only the first row has to fit.
      headerOverflow: Math.max(...[...document.querySelectorAll('.logo, .nav-foot button')]
        .map(e => box(e).right)) - width,
      pageOverflow: document.documentElement.scrollWidth - width,
    };
  });
  await page.unroute('**/*.woff2');
  return geometry;
}

for (const width of [320, 360, 412]) {
  test(`compact header does not shift when the web font loads (${width}px)`, async ({ page }) => {
    await page.setViewportSize({ width, height: 823 });
    const loaded = await headerGeometry(page);
    expect(loaded.plexLoaded, 'Plex loaded').toBe(true);

    // The second `monospace` keeps Chromium from shrinking the font size.
    for (const fallback of [undefined, 'monospace, monospace', 'serif']) {
      const geometry = fallback ? await headerGeometry(page, fallback) : loaded;
      const font = fallback ?? 'Plex';
      if (fallback) expect(geometry.plexLoaded, 'Plex blocked').toBe(false);
      expect(geometry.oneTopRow, `logo and buttons on one row, ${font}`).toBe(true);
      expect(geometry.linkRows, `links on one row, ${font}`).toBe(1);
      expect(geometry.headerOverflow, `logo and buttons fit, ${font}`).toBeLessThanOrEqual(0);
      expect(geometry.pageOverflow, `no horizontal page overflow, ${font}`).toBeLessThanOrEqual(0);
      expect(Math.abs(geometry.aboutTop - loaded.aboutTop), `main#about top, ${font}`).toBeLessThanOrEqual(1);
      expect(Math.abs(geometry.navHeight - loaded.navHeight), `nav height, ${font}`).toBeLessThanOrEqual(1);
    }
  });
}

// On a slow connection the page paints in a fallback first. Lines must break
// (near enough) where they will in Plex, or the text jumps when it arrives.
for (const width of [320, 360, 412]) {
  test(`text does not reflow when a late web font swaps in (${width}px)`, async ({ page }) => {
    await page.setViewportSize({ width, height: 823 });
    await page.route('**/*.woff2', async route => {
      await new Promise(resolve => setTimeout(resolve, 1500));
      await route.continue();
    });
    await page.addInitScript(() => {
      const w = window as unknown as { cls: number };
      w.cls = 0;
      new PerformanceObserver(list => {
        for (const entry of list.getEntries()) w.cls += (entry as unknown as { value: number }).value;
      }).observe({ type: 'layout-shift', buffered: true });
    });
    const plexLoaded = () => page.evaluate(() =>
      [...document.fonts].some(f => f.family.replace(/"/g, '') === 'IBM Plex Sans' && f.status === 'loaded'));

    await page.goto('/', { waitUntil: 'domcontentloaded' });
    await page.evaluate(() => new Promise(requestAnimationFrame));
    expect(await plexLoaded(), 'first paint is in the fallback').toBe(false);
    await expect.poll(plexLoaded, { message: 'Plex loaded' }).toBe(true);
    // Let the swapped layout paint, so the observer sees it.
    await page.waitForTimeout(500);

    expect(await page.evaluate(() => (window as unknown as { cls: number }).cls)).toBeLessThan(0.01);
  });
}
