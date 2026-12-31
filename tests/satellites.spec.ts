import { test, expect } from '@playwright/test';

// A real WebGL2 context, without a GPU, for the widget to mount.
test.use({ launchOptions: { args: ['--use-gl=angle', '--use-angle=swiftshader', '--enable-unsafe-swiftshader'] } });

test('satellite positions are never cached and legacy polls do not 404', async ({ request }) => {
  const current = await request.get('/api/satellites?v=2');
  expect(current.status()).toBe(200);
  expect(current.headers()['cache-control']).toBe('no-store');
  expect((await current.body()).subarray(0, 4)).toEqual(Buffer.from('SAT\x02'));

  // Old tabs poll this every second; 404s would get the visitor blocked.
  const legacy = await request.get('/api/satellites');
  expect(legacy.status()).toBe(410);
  expect(legacy.headers()['cache-control']).toBe('no-store');
});

// CI can't reach CelesTrak, so the server has no satellites there: feed the
// widget a snapshot in the wire format (satellite_wire.rs) instead.
test('globe widget shows the count and time of a binary snapshot', async ({ page }) => {
  const body = Buffer.alloc(16 + 2 * 7);
  body.write('SAT\x02');
  body.writeDoubleLE(Date.UTC(2026, 0, 1, 13, 45), 4);
  body.writeUInt32LE(2, 12);
  body.writeInt16LE(4000, 16); // x of a LEO satellite
  body.writeInt16LE(10000, 23); // x of an Astranis one, in GEO
  body.writeUInt8(0x84, 29);
  await page.route(/\/api\/satellites\?v=2(&i=\d+)?$/, route =>
    route.fulfill({ contentType: 'application/octet-stream', body }),
  );

  await page.goto('/#satellites');
  // It only polls while on screen.
  await page.locator('#sat-canvas').evaluate(el => el.scrollIntoView({ block: 'center', behavior: 'instant' }));
  await expect(page.locator('#sat-count')).toHaveText('2', { timeout: 20_000 });
  await expect(page.locator('#sat-time')).toHaveText('13:45');
});
