import { test, expect } from '@playwright/test';

const SECTIONS = ['about', 'cluster', 'satellites', 'life', 'path', 'photography'];

test('all section IDs present in DOM', async ({ page }) => {
  await page.goto('/');
  await page.waitForTimeout(5_000);

  for (const id of SECTIONS) {
    await expect(page.locator(`#${id}`), `#${id} should be in DOM`).toBeAttached();
  }
});

// Life/Pathfinding/Satellites are Rust WASM widgets Foster lazy-loads via
// fx-widget (widgets/*): nothing should be fetched until the section nears the
// viewport, then the module + its .wasm must load.
test('Life widget is lazy-loaded on scroll', async ({ page }) => {
  const widgetResponses: { url: string; status: number }[] = [];
  page.on('response', res => {
    if (res.url().includes('/widgets/life/')) widgetResponses.push({ url: res.url(), status: res.status() });
  });
  await page.goto('/');
  await page.waitForTimeout(3_000);
  expect(widgetResponses, 'no widget fetch before scrolling').toHaveLength(0);

  await page.locator('#life').scrollIntoViewIfNeeded();
  await expect.poll(() => widgetResponses.filter(r => r.url.endsWith('.wasm')).length, { timeout: 15_000 }).toBe(1);
  for (const r of widgetResponses) expect(r.status, r.url).toBe(200);
});

test('Game of Life canvas has non-zero dimensions', async ({ page }) => {
  await page.goto('/');
  await page.locator('#life').scrollIntoViewIfNeeded();
  await page.waitForTimeout(3_000);

  const canvas = page.locator('#life canvas').first();
  await expect(canvas).toBeVisible();

  const size = await canvas.evaluate(el => ({
    w: (el as HTMLCanvasElement).clientWidth,
    h: (el as HTMLCanvasElement).clientHeight,
  }));
  console.log(`Life canvas: ${size.w}×${size.h}`);
  expect(size.w, 'canvas width > 0').toBeGreaterThan(0);
  expect(size.h, 'canvas height > 0').toBeGreaterThan(0);
});

test('pathfinding canvases have non-zero dimensions', async ({ page }) => {
  await page.goto('/');
  await page.locator('#path').scrollIntoViewIfNeeded();
  await page.waitForTimeout(3_000);

  const canvases = page.locator('#path canvas');
  const count = await canvases.count();
  console.log(`Pathfinding canvases found: ${count}`);
  expect(count, 'at least one pathfinding canvas').toBeGreaterThan(0);

  const size = await canvases.first().evaluate(el => ({
    w: (el as HTMLCanvasElement).clientWidth,
    h: (el as HTMLCanvasElement).clientHeight,
  }));
  console.log(`First pathfinding canvas: ${size.w}×${size.h}`);
  expect(size.w, 'canvas width > 0').toBeGreaterThan(0);
  expect(size.h, 'canvas height > 0').toBeGreaterThan(0);
});

// Lighthouse "heading-order": each section starts at its one h1 and never
// jumps down more than a level. Reads the DOM, so hidden tabs count too.
test('headings never skip a level within a section', async ({ page }) => {
  await page.goto('/');
  const sections = await page.locator('main').evaluateAll(mains => mains.map(main => ({
    id: main.id,
    levels: Array.from(main.querySelectorAll('h1,h2,h3,h4,h5,h6'), h => Number(h.tagName[1])),
  })));
  expect(sections.length).toBeGreaterThan(0);
  for (const { id, levels } of sections) {
    expect(levels[0], `#${id} starts with an h1`).toBe(1);
    expect(levels.filter(l => l === 1), `#${id} has one h1`).toHaveLength(1);
    levels.slice(1).forEach((level, i) => {
      expect(level - levels[i], `#${id} headings ${levels.join(',')}`).toBeLessThanOrEqual(1);
    });
  }
});

// The card and panel titles are h2s for the outline only: they must not look
// like section dividers.
test('card titles do not get the section-divider style', async ({ page }) => {
  await page.goto('/');
  for (const selector of ['.cluster-header h2', '.life-settings-header h2']) {
    const title = page.locator(selector);
    await expect(title).toHaveCSS('border-top-width', '0px');
    await expect(title).toHaveCSS('padding-top', '0px');
    await expect(title).toHaveCSS('margin-top', '0px');
    await expect(title).toHaveCSS('margin-bottom', '0px');
  }
});

// The map is an <img>, so it can't inherit the page's colour: the land's fill
// is in the SVG and each theme sets the image's opacity.
test('world map has its own land colour, tuned per theme', async ({ page, request }) => {
  await page.goto('/');
  const maps = page.locator('.visitor-map img');
  await expect(maps).toHaveCount(2);
  for (const map of await maps.all()) {
    await expect(map).toHaveAttribute('src', '/world-map.svg?v=2');
  }

  const svg = await (await request.get('/world-map.svg?v=2')).text();
  expect(svg).toContain('fill="#64748b"');

  const opacity = (dark: boolean) => maps.first().evaluate((img, dark) => {
    document.documentElement.classList.toggle('dark', dark);
    return getComputedStyle(img).opacity;
  }, dark);
  expect(await opacity(true)).toBe('0.55');
  expect(await opacity(false)).toBe('0.4');
});
