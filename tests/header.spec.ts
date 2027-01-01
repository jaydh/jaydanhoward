import { test, expect } from '@playwright/test';

// The header is sticky on narrow screens, so its height is taken from every
// screenful of content. A logo row and one row of links fit in 120px; a second
// row of either, or links stacked in a column, does not.
test('header stays compact at 320px, also while scrolled', async ({ page }) => {
  await page.setViewportSize({ width: 320, height: 844 });
  await page.goto('/');
  await page.evaluate(() => document.fonts.ready);

  const nav = page.locator('nav');
  const height = async () => (await nav.boundingBox())!.height;
  expect(await height(), 'header height at the top').toBeLessThanOrEqual(120);

  // The issue was seen over the satellite globe.
  await page.locator('#satellites').evaluate(e => e.scrollIntoView());
  await expect(page.locator('#satellites > h1, #satellites > .narrow > h1').first()).toBeInViewport();
  expect(await height(), 'header height over the satellites section').toBeLessThanOrEqual(120);
});
