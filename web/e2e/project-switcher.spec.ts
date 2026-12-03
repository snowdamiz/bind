import { expect, test, type Locator, type Page } from "@playwright/test";
import { focusVisible, menuButton, menuSheet, signInWithGitHub, switcher } from "./helpers.ts";

test("switching projects round-trips through the URL, reload and history", async ({ page }) => {
  await signInWithGitHub(page, "/acme/storefront/logs");
  await expect(switcher(page)).toContainText("Storefront");

  await switcher(page).click();
  await page.getByRole("link", { name: "Payments API" }).click();
  await expect(page).toHaveURL("/acme/payments/logs");
  await expect(page.getByRole("heading", { name: "Logs", level: 1 })).toBeVisible();
  await expect(switcher(page)).toContainText("Payments API");
  await expect(page).toHaveTitle("Logs · Payments API · dipper");

  await page.reload();
  await expect(switcher(page)).toContainText("Payments API");

  await page.goBack();
  await expect(page).toHaveURL("/acme/storefront/logs");
  await expect(switcher(page)).toContainText("Storefront");
  await page.goForward();
  await expect(switcher(page)).toContainText("Payments API");

  await switcher(page).click();
  await page.getByRole("link", { name: "iOS app" }).click();
  await expect(page).toHaveURL("/night-shift/ios-app/logs");
  await expect(switcher(page)).toContainText("Night Shift Labs");

  await page.goto("/");
  await expect(page).toHaveURL("/night-shift/ios-app/dashboards");

  await switcher(page).click();
  await page.getByRole("link", { name: "Storefront" }).click();
  await expect(page).toHaveURL("/acme/storefront/dashboards");
  await expect(switcher(page)).toContainText("Storefront");
});

test("the switcher works from the keyboard and gives focus back", async ({ page }) => {
  await signInWithGitHub(page, "/acme/storefront/chat");

  await switcher(page).focus();
  await page.keyboard.press("Enter");
  await expect(switcher(page)).toHaveAttribute("aria-expanded", "true");
  const current = page.getByRole("link", { name: "Storefront" });
  await expect(current).toBeFocused();
  await expect(current).toHaveAttribute("aria-current", "true");

  await page.keyboard.press("ArrowDown");
  await expect(page.getByRole("link", { name: "Payments API" })).toBeFocused();
  await page.keyboard.press("Escape");
  await expect(switcher(page)).toHaveAttribute("aria-expanded", "false");
  await expect(switcher(page)).toBeFocused();

  await page.keyboard.press("Enter");
  await page.keyboard.press("End");
  await expect(page.getByRole("link", { name: "iOS app" })).toBeFocused();
  await page.keyboard.press("Enter");
  await expect(page).toHaveURL("/night-shift/ios-app/chat");
  await expect(switcher(page)).toHaveAttribute("aria-expanded", "false");
  await expect(switcher(page)).toBeFocused();
});

test("an unknown project keeps the shell and offers the switcher", async ({ page }) => {
  await signInWithGitHub(page, "/acme/storefront/logs");
  await page.goto("/acme/does-not-exist/logs");
  await expect(page.getByRole("heading", { name: "Project not found" })).toBeVisible();
  await switcher(page).click();
  await page.getByRole("link", { name: "Payments API" }).click();
  await expect(page).toHaveURL("/acme/payments/logs");
});

test("the project root opens dashboards, and an org opens its first project", async ({ page }) => {
  await signInWithGitHub(page, "/acme/payments");
  await expect(page).toHaveURL("/acme/payments/dashboards");
  await page.goto("/night-shift");
  await expect(page).toHaveURL("/night-shift/ios-app/dashboards");
});

type How = "click" | "tap" | "keyboard" | "script";

// A screen reader activates a control the way el.click() does, with a click of detail 0.
async function press(page: Page, how: How, target: Locator) {
  if (how === "tap") await target.tap();
  else if (how === "click") await target.click();
  else if (how === "script") await target.evaluate((el: HTMLElement) => el.click());
  else {
    await target.focus();
    await page.keyboard.press("Enter");
  }
}

const rings = (how: How) => how === "keyboard" || how === "script";
const VIEWPORTS = { sheet: { width: 390, height: 844 }, sidebar: { width: 1024, height: 768 } };
const BACK = {
  sheet: { name: "the menu button", ring: 'button "Menu"' },
  sidebar: { name: "the switcher's button", ring: 'button "AcmePayments API, switch project"' },
};

for (const where of ["sidebar", "sheet"] as const) {
  for (const how of ["click", "tap", "keyboard", "script"] as const) {
    test.describe(`in the ${where}, by ${how}`, () => {
      test.use({ viewport: VIEWPORTS[where], hasTouch: how === "tap" });

      const start = async (page: Page) => {
        await signInWithGitHub(page, "/acme/storefront/logs");
        if (where === "sheet") {
          await press(page, how, menuButton(page));
          await expect(menuSheet(page)).toBeVisible();
        }
      };

      test(`opening the switcher focuses the current project ${rings(how) ? "with" : "without"} a focus ring`, async ({ page }) => {
        await start(page);
        await press(page, how, switcher(page));
        const current = page.getByRole("region", { name: "Switch project" }).getByRole("link", { name: "Storefront" });
        await expect(current).toBeFocused();
        expect(await focusVisible(page)).toEqual(rings(how) ? ['a "Storefront"'] : []);
      });

      test("Escape gives focus back to the switcher's button, and a second press on the button closes the panel", async ({ page }) => {
        await start(page);
        const panel = page.getByRole("region", { name: "Switch project" });
        await press(page, how, switcher(page));
        await expect(panel).toBeVisible();
        await page.keyboard.press("Escape");
        await expect(panel).toBeHidden();
        await expect(switcher(page)).toBeFocused();
        await press(page, how, switcher(page));
        await expect(panel).toBeVisible();
        await press(page, how, switcher(page));
        await expect(panel).toBeHidden();
        await expect(switcher(page)).toHaveAttribute("aria-expanded", "false");
      });

      test(`choosing another project gives focus back to ${BACK[where].name} ${rings(how) ? "with" : "without"} a focus ring`, async ({ page }) => {
        await start(page);
        await press(page, how, switcher(page));
        await press(page, how, page.getByRole("region", { name: "Switch project" }).getByRole("link", { name: "Payments API" }));
        await expect(page).toHaveURL("/acme/payments/logs");
        await expect(where === "sheet" ? menuButton(page) : switcher(page)).toBeFocused();
        expect(await focusVisible(page)).toEqual(rings(how) ? [BACK[where].ring] : []);
      });
    });
  }

  test.describe(`in the ${where}, each press decides its own ring`, () => {
    test.use({ viewport: VIEWPORTS[where], hasTouch: true });

    for (const [first, second] of [["tap", "script"], ["script", "tap"], ["click", "keyboard"], ["keyboard", "click"]] as const) {
      test(`a ${first} press, then the switcher by ${second}, then a project by ${first}`, async ({ page }) => {
        await signInWithGitHub(page, "/acme/storefront/logs");
        if (where === "sheet") await press(page, first, menuButton(page));
        else await press(page, first, page.getByRole("complementary").getByRole("link", { name: "Logs" }));
        await press(page, second, switcher(page));
        const panel = page.getByRole("region", { name: "Switch project" });
        await expect(panel.getByRole("link", { name: "Storefront" })).toBeFocused();
        expect(await focusVisible(page), `the switcher opened by ${second}`).toEqual(rings(second) ? ['a "Storefront"'] : []);
        await press(page, first, panel.getByRole("link", { name: "Payments API" }));
        await expect(page).toHaveURL("/acme/payments/logs");
        await expect(where === "sheet" ? menuButton(page) : switcher(page)).toBeFocused();
        expect(await focusVisible(page), `a project chosen by ${first}`).toEqual(rings(first) ? [BACK[where].ring] : []);
      });
    }
  });
}
