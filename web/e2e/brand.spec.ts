import { expect, test, type Locator, type Page } from "@playwright/test";
import { openMenu, signInWithGitHub } from "./helpers.ts";

const LOGO_RATIO = 466 / 112;
const ICON_RATIO = 50 / 42;

// docs/brand.md: the mark is ink on a light surface and white on a dark one.
const BRAND_INK = { light: "rgb(28, 29, 32)", dark: "rgb(255, 255, 255)" };

async function expectLogo(logo: Locator, ratio: number, colorScheme: keyof typeof BRAND_INK) {
  await expect(logo).toBeVisible();
  expect(await logo.evaluate((svg) => getComputedStyle(svg.querySelector("g") ?? svg).fill)).toBe(BRAND_INK[colorScheme]);
  const box = await logo.boundingBox();
  expect(box && box.width / box.height).toBeCloseTo(ratio, 1);
}

const logoIn = (scope: Page | Locator) => scope.getByRole("img", { name: "dipper", exact: true });

for (const colorScheme of ["light", "dark"] as const) {
  test.describe(`${colorScheme} theme`, () => {
    test.use({ colorScheme });

    test("sign-in and the project shell draw the wordmark in the brand ink for the scheme", async ({ page }) => {
      await page.goto("/login");
      await expect(page.getByRole("heading", { name: "Sign in to dipper" })).toBeVisible();
      await expectLogo(logoIn(page), LOGO_RATIO, colorScheme);

      await signInWithGitHub(page, "/acme/storefront/logs");
      await expect(page.getByRole("heading", { name: "Logs", level: 1 })).toBeVisible();
      await expectLogo(logoIn(page), LOGO_RATIO, colorScheme);
    });

    test("the phone bar shows the icon, and its sheet the wordmark, both in the brand ink for the scheme", async ({ page }) => {
      await page.setViewportSize({ width: 390, height: 844 });
      await signInWithGitHub(page, "/acme/storefront/logs");
      await expectLogo(logoIn(page), ICON_RATIO, colorScheme);
      await openMenu(page);
      await expectLogo(logoIn(page.getByRole("dialog", { name: "Menu" })), LOGO_RATIO, colorScheme);
    });
  });
}

test("the page links the brand favicon", async ({ page, request }) => {
  await page.goto("/login");
  await expect(page.locator('link[rel="icon"]')).toHaveAttribute("href", "/brand/favicon.svg");
  const response = await request.get("/brand/favicon.svg");
  expect(response.status()).toBe(200);
  expect(response.headers()["content-type"]).toContain("image/svg+xml");
  expect(await response.text()).toContain("<title>dipper</title>");
});
