import { test, expect, Page } from '@playwright/test';

// The web font swaps in after first paint. The header must not change height
// when it does (that moved all of main#about on phones: CLS 0.302), even when
// no metric-matched local fallback exists and the fallback is much wider or
// narrower than Plex.

async function headerGeometry(page: Page, fallback?: string) {
  if (fallback) await page.route('**/*.woff2', route => route.abort());
  await page.goto('/');
  if (fallback) await page.addStyleTag({ content: `body { font-family: ${fallback} !important; }` });
  await page.evaluate(() => document.fonts.ready);
  const geometry = await page.evaluate(() => ({
    navHeight: document.querySelector('nav')!.getBoundingClientRect().height,
    aboutTop: document.querySelector('main#about')!.getBoundingClientRect().top,
    plexLoaded: [...document.fonts].some(f => f.family.replace(/"/g, '') === 'IBM Plex Sans' && f.status === 'loaded'),
    // Rightmost header link or button past the viewport edge.
    overflow: Math.max(...[...document.querySelectorAll('.nav-links > a, nav .icon-btn')]
      .map(e => e.getBoundingClientRect().right)) - document.documentElement.clientWidth,
  }));
  await page.unroute('**/*.woff2');
  return geometry;
}

for (const width of [320, 360, 412]) {
  test(`header does not shift when the web font loads (${width}px)`, async ({ page }) => {
    await page.setViewportSize({ width, height: 823 });
    const loaded = await headerGeometry(page);
    expect(loaded.plexLoaded, 'Plex loaded').toBe(true);
    expect(loaded.overflow, 'header fits the viewport').toBeLessThanOrEqual(0);

    for (const fallback of ['monospace', 'serif']) {
      const before = await headerGeometry(page, fallback);
      expect(before.plexLoaded, 'Plex blocked').toBe(false);
      expect(Math.abs(before.aboutTop - loaded.aboutTop), `main#about top, ${fallback}`).toBeLessThanOrEqual(1);
      expect(Math.abs(before.navHeight - loaded.navHeight), `nav height, ${fallback}`).toBeLessThanOrEqual(1);
    }
  });
}
