import { test, expect, Page } from '@playwright/test';

// Sections below the first screen skip layout until they come near it
// (content-visibility: auto). Jumping to them and what overflows inside them
// must behave as if they were always laid out.

const LINKS = ['trace', 'cluster', 'satellites', 'life', 'path', 'photography', 'about'];

async function headingBelowHeader(page: Page, id: string) {
  return page.evaluate(id => {
    const h = document.querySelector(`#${id} h1`)!.getBoundingClientRect();
    const nav = document.querySelector('nav')!.getBoundingClientRect();
    // The desktop nav is a side rail, not a header.
    const header = nav.width >= innerWidth ? nav.bottom : 0;
    return h.top >= header - 1 && h.bottom <= innerHeight + 1;
  }, id);
}

for (const viewport of [{ width: 412, height: 823 }, { width: 1440, height: 900 }]) {
  test(`nav links land on their section and highlight it (${viewport.width}px)`, async ({ page }) => {
    await page.setViewportSize(viewport);
    await page.goto('/');
    // The spy machine runs in the WASM client: wait until it is live.
    await expect(page.locator('.nav-links a[href="#about"]')).toHaveClass(/active/);

    for (const id of LINKS) {
      const link = page.locator(`.nav-links a[href="#${id}"]`);
      await link.click();
      await expect.poll(() => headingBelowHeader(page, id), { message: `#${id} heading in view` }).toBe(true);
      await expect(link, `#${id} highlighted`).toHaveClass(/active/);
      // Still there once the sections around it have been laid out.
      await page.waitForTimeout(500);
      expect(await headingBelowHeader(page, id), `#${id} heading stays in view`).toBe(true);
    }
  });
}

test('off-screen sections are skipped, and what overflows a section is not clipped', async ({ page }) => {
  await page.setViewportSize({ width: 320, height: 700 });
  await page.goto('/');
  for (const id of ['trace', 'cluster', 'satellites', 'life', 'path']) {
    await expect(page.locator(`#${id}`)).toHaveCSS('content-visibility', 'auto');
  }

  await page.locator('#life').scrollIntoViewIfNeeded();
  const panel = page.locator('#life-settings-panel');
  // The button does nothing until the lazy widget has mounted.
  await expect(async () => {
    if (!(await panel.isVisible())) await page.locator('#life-settings-toggle').click();
    await expect(panel).toBeVisible({ timeout: 1_000 });
  }).toPass();
  // Paint containment clips at the section's padding box (its border box here).
  const clipped = await panel.evaluate(el => {
    const p = el.getBoundingClientRect();
    const s = el.closest('main')!.getBoundingClientRect();
    return p.left < s.left || p.right > s.right || p.top < s.top || p.bottom > s.bottom;
  });
  expect(clipped, 'Life settings panel inside its section').toBe(false);
});

test('photo lightbox covers the viewport', async ({ page }) => {
  await page.setViewportSize({ width: 412, height: 823 });
  await page.goto('/');
  await page.locator('#photography').scrollIntoViewIfNeeded();
  // Shown directly: CI and local servers have no photos to click.
  const lightbox = page.locator('.lightbox');
  // Not before the client's first render, which hides the viewer again.
  const viewer = lightbox.locator('..');
  await expect(viewer).toHaveAttribute('style', /display: none/);
  await viewer.evaluate(el => { el.style.display = 'block'; });
  expect(await lightbox.boundingBox()).toEqual({ x: 0, y: 0, width: 412, height: 823 });
});
