import AxeBuilder from "@axe-core/playwright";
import { expect, test, type Page } from "@playwright/test";
import { freshAccount, signInWithEmail, signInWithGitHub, snippet, switcher, uniqueEmail } from "./helpers.ts";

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

    test("the log stream with live tail, filters and an open line passes axe", async ({ page }, info) => {
      await signInWithGitHub(page, "/acme/storefront/logs?range=24h&live=1&f=service:eq:checkout");
      await expect(page.getByText("Live", { exact: true })).toBeVisible();
      await page.getByRole("list", { name: "Log lines" }).getByRole("button").first().click();
      await expect(page.getByRole("complementary", { name: "Log line" })).toBeVisible();
      await expectNoViolations(page);
      await page.screenshot({ path: `${SCREENSHOTS}/${info.project.name}-${colorScheme}-logs.png` });

      await page.getByLabel("Time range", { exact: true }).selectOption("custom");
      await page.goto("/acme/payments/logs");
      await expect(page.getByText("No log lines in the last hour")).toBeVisible();
      await expectNoViolations(page);
    });

    test("the registry list and template detail pass axe", async ({ page }, info) => {
      await signInWithGitHub(page, "/acme/storefront/registry");
      const templates = page.getByRole("list", { name: "Templates" });
      await expect(templates).toBeVisible();
      await expectNoViolations(page);
      await page.screenshot({ path: `${SCREENSHOTS}/${info.project.name}-${colorScheme}-registry.png` });
      await templates.getByRole("link", { name: "order {order_id} paid {amount} in {elapsed}ms" }).click();
      await expect(page.getByRole("list", { name: "Samples" })).toBeVisible();
      await expectNoViolations(page);
      await page.screenshot({ path: `${SCREENSHOTS}/${info.project.name}-${colorScheme}-template.png` });

      await page.goto("/acme/payments/registry");
      await expect(page.getByText("No templates yet")).toBeVisible();
      await expectNoViolations(page);
    });

    test("the onboarding screens pass axe", async ({ page, request }, info) => {
      const account = freshAccount(`axe-${colorScheme}`);
      await signInWithEmail(page, request, account.email);
      await expect(page.getByRole("heading", { name: "Create your project" })).toBeVisible();
      await expectNoViolations(page);
      await page.screenshot({ path: `${SCREENSHOTS}/${info.project.name}-${colorScheme}-new.png` });

      await page.getByText("Addresses, service and environment").click();
      await page.getByLabel("Organization URL name").fill("acme");
      await page.getByRole("button", { name: "Create project" }).click();
      await expect(page.getByText("The organization URL name acme is taken.", { exact: false })).toBeVisible();
      await expectNoViolations(page);
      await page.screenshot({ path: `${SCREENSHOTS}/${info.project.name}-${colorScheme}-new-taken.png`, fullPage: true });

      await page.getByLabel("Organization URL name").fill(account.orgSlug);
      await page.getByRole("button", { name: "Create project" }).click();
      await expect(page.getByRole("button", { name: "Connect GitHub" })).toBeVisible();
      await expectNoViolations(page);
      await page.getByText("Save your ingest keys before opening GitHub").click();
      await expectNoViolations(page);
      await page.getByRole("link", { name: "Connect later" }).click();
      await expect(page.getByRole("region", { name: "Waiting for the first log" })).toBeVisible();
      await expectNoViolations(page);
      await page.screenshot({ path: `${SCREENSHOTS}/${info.project.name}-${colorScheme}-install-waiting.png`, fullPage: true });

      const key = /bsk_\w+/.exec((await snippet(page, "environment variable").textContent()) ?? "")?.[0] ?? "";
      const sent = await request.post("/__fixture/ingest", { headers: { Authorization: `Bearer ${key}` }, data: { body: "Bind is connected" } });
      expect(sent.status()).toBe(202);
      await expect(page.getByRole("region", { name: "First log received" })).toBeVisible();
      await expectNoViolations(page);
      await page.screenshot({ path: `${SCREENSHOTS}/${info.project.name}-${colorScheme}-install-received.png`, fullPage: true });

      await page.context().clearCookies();
      await signInWithGitHub(page, "/acme/storefront/onboarding/install?stack=swift");
      await expect(page.getByText("Matched the logging call at", { exact: false })).toBeVisible();
      await expectNoViolations(page);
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
