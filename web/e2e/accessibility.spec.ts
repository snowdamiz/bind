import AxeBuilder from "@axe-core/playwright";
import { expect, test, type Page } from "@playwright/test";
import { signInWithGitHub, switcher, uniqueEmail } from "./helpers.ts";

const SCREENSHOTS = "test-results/screens";

async function expectNoViolations(page: Page) {
  const { violations } = await new AxeBuilder({ page }).withTags(["wcag2a", "wcag2aa", "wcag21a", "wcag21aa", "wcag22aa", "best-practice"]).analyze();
  expect(violations.map((v) => `${v.id}: ${v.nodes.map((n) => n.target.join(" ")).join(", ")}`)).toEqual([]);
}

for (const colorScheme of ["light", "dark"] as const) {
  test.describe(`${colorScheme} theme`, () => {
    test.use({ colorScheme });

    test("the sign-in screens pass axe", async ({ page }, info) => {
      await page.goto("/login");
      await expect(page.getByRole("heading", { name: "Sign in to Bind" })).toBeVisible();
      await expectNoViolations(page);
      await page.screenshot({ path: `${SCREENSHOTS}/${info.project.name}-${colorScheme}-login.png` });

      await page.getByLabel("Work email").fill(uniqueEmail("axe"));
      await page.getByRole("button", { name: "Email me a sign-in link" }).click();
      await expect(page.getByRole("heading", { name: "Check your inbox" })).toBeVisible();
      await expectNoViolations(page);
      await page.screenshot({ path: `${SCREENSHOTS}/${info.project.name}-${colorScheme}-check-inbox.png` });

      await page.goto("/login/confirm?token=nope");
      await expect(page.getByRole("heading", { name: "This link no longer works" })).toBeVisible();
      await expectNoViolations(page);

      await page.goto("/login/github/confirm");
      await expect(page.getByRole("heading", { name: "GitHub sign-in did not finish" })).toBeVisible();
      await expectNoViolations(page);
    });

    test("the project shell and the open switcher pass axe", async ({ page }, info) => {
      await signInWithGitHub(page, "/acme/storefront/logs");
      await expect(page.getByRole("heading", { name: "Logs", level: 1 })).toBeVisible();
      await expectNoViolations(page);
      await page.screenshot({ path: `${SCREENSHOTS}/${info.project.name}-${colorScheme}-shell.png` });

      await switcher(page).click();
      await expect(page.getByRole("region", { name: "Switch project" })).toBeVisible();
      await expectNoViolations(page);
      await page.screenshot({ path: `${SCREENSHOTS}/${info.project.name}-${colorScheme}-switcher.png` });
    });
  });
}

test("a keyboard user can skip to the content", async ({ page, browserName }) => {
  await signInWithGitHub(page, "/acme/storefront/logs");
  await page.reload();
  await page.keyboard.press(browserName === "webkit" ? "Alt+Tab" : "Tab");
  const skip = page.getByRole("link", { name: "Skip to content" });
  await expect(skip).toBeFocused();
  await page.keyboard.press("Enter");
  await expect(page.getByRole("main")).toBeFocused();
});
