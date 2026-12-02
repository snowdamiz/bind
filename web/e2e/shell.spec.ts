import { expect, test, type Locator } from "@playwright/test";
import { contrast, signInWithGitHub, switcher } from "./helpers.ts";

test.describe("reduced motion", () => {
  test.use({ reducedMotion: "reduce" });

  test("pressing a nav link, the switcher or Sign out does not shrink it, and the switcher opens and closes without a transition", async ({ page }) => {
    await signInWithGitHub(page, "/acme/storefront/logs");
    const pressed = async (target: Locator) => {
      await target.hover();
      await page.mouse.down();
      const scale = await target.evaluate((el) => getComputedStyle(el).scale);
      await page.mouse.move(0, 0);
      await page.mouse.up();
      return scale;
    };
    expect(await pressed(page.getByRole("navigation").getByRole("link").first()), "a nav link").toBe("none");
    expect(await pressed(switcher(page)), "the switcher").toBe("none");
    expect(await pressed(page.getByRole("button", { name: "Sign out" })), "Sign out").toBe("none");

    const panel = page.getByRole("region", { name: "Switch project" });
    const panelEvenWhenHidden = page.locator(`[id="${await switcher(page).getAttribute("aria-controls")}"]`);
    const durations = () => panelEvenWhenHidden.evaluate((el) => [getComputedStyle(el).transitionDuration, getComputedStyle(el).transitionDelay].join(", ").split(", "));
    await switcher(page).click();
    await expect(panel).toBeVisible();
    expect(new Set(await durations()), "opening").toEqual(new Set(["0s"]));
    await page.keyboard.press("Escape");
    await expect(panel).toBeHidden();
    expect(new Set(await durations()), "closing").toEqual(new Set(["0s"]));
  });
});

test.describe("phone", () => {
  test.use({ viewport: { width: 390, height: 844 } });

  for (const hasTouch of [false, true]) {
    test.describe(hasTouch ? "tap" : "click", () => {
      test.use({ hasTouch });

      test("a press at the faded end of the area row opens the partly hidden link under it", async ({ page }) => {
        await signInWithGitHub(page, "/acme/storefront/dashboards");
        const nav = page.getByRole("navigation", { name: "Project" });
        const edge = await nav.evaluate((el) => el.getBoundingClientRect().right);
        const x = edge - 4;
        const boxes = await nav.getByRole("link").evaluateAll((links) =>
          links.map((link) => {
            const { left, right, top, height } = link.getBoundingClientRect();
            return { href: link.getAttribute("href"), left, right, top, height };
          }),
        );
        const hidden = boxes.find((box) => box.left < edge - 8 && box.right > edge);
        expect(hidden, "a link runs past the row's visible end and covers its last 8px").toBeDefined();
        const y = hidden!.top + hidden!.height / 2;

        if (hasTouch) await page.touchscreen.tap(x, y);
        else await page.mouse.click(x, y);
        await expect.poll(() => new URL(page.url()).pathname).toBe(hidden!.href);
      });
    });
  }

  test("a failed sign-out puts its message on its own row and leaves the logo, avatar and button in place", async ({ page }) => {
    await signInWithGitHub(page, "/acme/storefront/dashboards");
    await page.route("**/v1/auth/logout", (route) => route.fulfill({ status: 500, body: "" }));
    const sidebar = page.getByRole("complementary");
    const firstRow = {
      logo: sidebar.getByRole("img", { name: "dipper" }),
      avatar: sidebar.locator("[aria-hidden=true]").filter({ hasText: /^[A-Z?]{1,2}$/ }),
      button: sidebar.getByRole("button", { name: "Sign out" }),
    };
    const boxes = async () =>
      Object.fromEntries(await Promise.all(Object.entries(firstRow).map(async ([name, el]) => [name, (await el.boundingBox())!] as const)));
    const before = await boxes();
    const midline = (box: { y: number; height: number }) => Math.round(box.y + box.height / 2);

    await firstRow.button.click();
    const alert = sidebar.getByRole("alert");
    await expect(alert).toHaveText("Sign out failed. Try again.");
    const after = await boxes();
    for (const name of Object.keys(firstRow)) expect(midline(after[name]!), `${name} stays on the first row`).toBe(midline(before[name]!));
    expect(new Set(Object.values(after).map(midline)).size, "the first row shares one midline").toBe(1);

    const message = (await alert.boundingBox())!;
    expect(message.y, "the message sits below the first row").toBeGreaterThanOrEqual(Math.max(...Object.values(after).map((box) => box.y + box.height)));
    const content = await sidebar.evaluate((el) => {
      const style = getComputedStyle(el);
      return el.clientWidth - parseFloat(style.paddingLeft) - parseFloat(style.paddingRight);
    });
    expect(Math.abs(message.width - content), "the message spans the sidebar").toBeLessThanOrEqual(1);
  });
});

for (const colorScheme of ["light", "dark"] as const) {
  test.describe(`${colorScheme} current marks`, () => {
    test.use({ colorScheme, reducedMotion: "reduce" });

    test("the current area and the current project carry a mark at 3:1 against the ground and the hover fill", async ({ page }) => {
      await signInWithGitHub(page, "/acme/storefront/logs");
      const fill = (el: Locator) => el.evaluate((node) => getComputedStyle(node).backgroundColor);
      const ground = (el: Locator) =>
        el.evaluate((node) => {
          for (let up = node.parentElement; up; up = up.parentElement) {
            const color = getComputedStyle(up).backgroundColor;
            if (color !== "rgba(0, 0, 0, 0)" && color !== "transparent") return color;
          }
          return getComputedStyle(document.body).backgroundColor;
        });
      const below3 = async (mark: string, grounds: Record<string, string>) => {
        const low: string[] = [];
        for (const [name, color] of Object.entries(grounds)) {
          const ratio = await contrast(page, mark, color);
          if (ratio < 3) low.push(`${name} ${ratio.toFixed(2)}:1`);
        }
        return low;
      };

      const nav = page.getByRole("navigation", { name: "Project" });
      const area = nav.getByRole("link", { name: "Logs" });
      const other = nav.getByRole("link", { name: "Chat" });
      const bar = await area.evaluate((el) => {
        const style = getComputedStyle(el, "::before");
        return { shown: style.content !== "none" && parseFloat(style.width) >= 2 && parseFloat(style.height) >= 12, color: style.backgroundColor };
      });
      expect(bar.shown, "the current area has a bar").toBe(true);
      expect(await other.evaluate((el) => getComputedStyle(el, "::before").content), "another area has none").toBe("none");
      const areaGrounds = { ground: await ground(area), current: await fill(area) };
      await other.hover();
      expect(await below3(bar.color, { ...areaGrounds, hover: await fill(other) }), "the bar").toEqual([]);

      await switcher(page).click();
      const panel = page.getByRole("region", { name: "Switch project" });
      const project = panel.getByRole("link", { name: "Storefront" });
      const another = panel.getByRole("link", { name: "Payments API" });
      const check = project.locator("svg");
      await expect(check, "the current project has a check").toBeVisible();
      await expect(another.locator("svg"), "another project has none").toBeHidden();
      const checkColor = await check.evaluate((el) => getComputedStyle(el).color);
      const projectGrounds = { ground: await ground(project), current: await fill(project) };
      await another.hover();
      expect(await below3(checkColor, { ...projectGrounds, hover: await fill(another) }), "the check").toEqual([]);
    });
  });
}
