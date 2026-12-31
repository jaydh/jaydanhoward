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
  // Off-screen widgets don't draw, so bring this one into view first.
  await canvases.first().evaluate(el => el.scrollIntoView({ block: 'center', behavior: 'instant' }));
  const zeros = Array((await canvases.count()) * 2).fill(0);
  await expect.poll(() => sizeError(canvases, scale), { timeout: 20_000 }).toEqual(zeros);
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
