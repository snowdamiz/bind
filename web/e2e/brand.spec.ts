import { expect, test, type Page } from "@playwright/test";
import { signInWithGitHub } from "./helpers.ts";

// The logo and favicon are the approved SVGs in public/brand (docs/brand.md).
const LOGO_RATIO = 540 / 112;

async function expectLogo(page: Page, asset: string) {
  const logo = page.getByRole("img", { name: "Logturn", exact: true });
  await expect(logo).toBeVisible();
  await expect
    .poll(() => logo.evaluate((img: HTMLImageElement) => (img.complete && img.naturalWidth > 0 ? new URL(img.currentSrc).pathname : "not loaded")))
    .toBe(asset);
  const box = await logo.boundingBox();
  expect(box && box.width / box.height).toBeCloseTo(LOGO_RATIO, 1);
}

for (const [colorScheme, asset] of [
  ["light", "/brand/logo.svg"],
  ["dark", "/brand/logo-inverse.svg"],
] as const) {
  test.describe(`${colorScheme} theme`, () => {
    test.use({ colorScheme });

    test(`sign-in and the project shell show ${asset}`, async ({ page }) => {
      await page.goto("/login");
      await expect(page.getByRole("heading", { name: "Sign in to Logturn" })).toBeVisible();
      await expectLogo(page, asset);

      await signInWithGitHub(page, "/acme/storefront/logs");
      await expect(page.getByRole("heading", { name: "Logs", level: 1 })).toBeVisible();
      await expectLogo(page, asset);
    });
  });
}

test("the page links the brand favicon", async ({ page, request }) => {
  await page.goto("/login");
  await expect(page.locator('link[rel="icon"]')).toHaveAttribute("href", "/brand/favicon.svg");
  const response = await request.get("/brand/favicon.svg");
  expect(response.status()).toBe(200);
  expect(response.headers()["content-type"]).toContain("image/svg+xml");
  expect(await response.text()).toContain("<title>Logturn</title>");
});
