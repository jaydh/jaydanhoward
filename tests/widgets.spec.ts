import { test, expect, Locator, Page } from '@playwright/test';

// The widgets need a real WebGL2 context to draw (and so to size a canvas);
// SwiftShader provides one on machines without a GPU.
test.use({
  deviceScaleFactor: 2,
  viewport: { width: 1280, height: 800 },
  launchOptions: { args: ['--use-gl=angle', '--use-angle=swiftshader', '--enable-unsafe-swiftshader'] },
});

// Backing store size minus the expected size, per canvas; all zeros when sharp.
function sizeError(canvases: Locator, scale: number) {
  return canvases.evaluateAll(
    (els, scale) =>
      (els as HTMLCanvasElement[]).flatMap(c => [
        c.width - Math.round(c.clientWidth * scale),
        c.height - Math.round(c.clientHeight * scale),
      ]),
    scale,
  );
}

async function expectSharp(canvases: Locator, scale: number) {
  // Off-screen widgets and panels don't draw, so bring each one into view first.
  for (const canvas of await canvases.all()) {
    await canvas.evaluate(el => el.scrollIntoView({ block: 'center', behavior: 'instant' }));
    await expect.poll(() => sizeError(canvas, scale), { timeout: 20_000 }).toEqual([0, 0]);
  }
}

// Change the DPR of the open page, as moving a window between screens does.
async function setDpr(page: Page, deviceScaleFactor: number) {
  const cdp = await page.context().newCDPSession(page);
  await cdp.send('Emulation.setDeviceMetricsOverride', {
    ...page.viewportSize()!,
    deviceScaleFactor,
    mobile: false,
  });
}

for (const [name, section, selector] of [
  ['Life', 'life', '#life-canvas'],
  ['Pathfinding', 'path', '#pathfinding-widget .pf-panel canvas'],
  ['Satellites', 'satellites', '#sat-canvas'],
]) {
  test(`${name} canvas follows devicePixelRatio across resizes`, async ({ page }) => {
    await page.goto(`/#${section}`);
    const canvases = page.locator(selector);

    await expectSharp(canvases, 2);
    await page.setViewportSize({ width: 320, height: 700 });
    await expectSharp(canvases, 2);
    await page.setViewportSize({ width: 844, height: 390 });
    await expectSharp(canvases, 2);

    await setDpr(page, 1);
    await expectSharp(canvases, 1);
    await setDpr(page, 3); // capped at 2
    await expectSharp(canvases, 2);
  });
}

test('pathfinding draws a panel only once it is on screen, even when paused', async ({ page }) => {
  await page.setViewportSize({ width: 393, height: 727 });
  await page.goto('/#path');
  const canvases = page.locator('#pathfinding-widget .pf-panel canvas');
  await canvases.first().evaluate(el => el.scrollIntoView({ block: 'start', behavior: 'instant' }));
  await expect.poll(() => sizeError(canvases.first(), 2), { timeout: 20_000 }).toEqual([0, 0]);

  // Never drawn, so its backing store still has the HTML default size.
  const last = canvases.last();
  await expect(last).not.toBeInViewport();
  await expect(last).toHaveJSProperty('width', 300);
  // Its search steps all the same.
  await expect(page.locator('#pathfinding-widget .pf-meta').last()).toContainText('steps');

  await page.locator('#pf-toggle-run').click();
  await last.evaluate(el => el.scrollIntoView({ block: 'center', behavior: 'instant' }));
  await expect.poll(() => sizeError(last, 2)).toEqual([0, 0]);
});

test('satellite globe controls do not overlap at 320px', async ({ page }) => {
  await page.setViewportSize({ width: 320, height: 700 });
  await page.goto('/#satellites');
  const boxes = await Promise.all(
    ['.sat-controls-zoom', '.sat-controls-preset', '.sat-hud'].map(async s => (await page.locator(s).boundingBox())!),
  );
  for (const [i, a] of boxes.entries()) {
    for (const b of boxes.slice(i + 1)) {
      const apart =
        a.x + a.width <= b.x || b.x + b.width <= a.x || a.y + a.height <= b.y || b.y + b.height <= a.y;
      expect(apart, `${JSON.stringify(a)} overlaps ${JSON.stringify(b)}`).toBe(true);
    }
  }
});
