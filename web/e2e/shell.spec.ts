import { expect, test, type Locator, type Page } from "@playwright/test";
import { contrast, focusVisible, menuButton, menuSheet, openMenu, signInWithGitHub, switcher } from "./helpers.ts";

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

  const PHONES = [
    { width: 390, height: 844 },
    { width: 360, height: 640 },
    { width: 320, height: 568 },
    { width: 667, height: 375 },
  ];

  for (const viewport of PHONES) {
    test.describe(`${viewport.width}x${viewport.height}`, () => {
      test.use({ viewport });

      test("one bar of at most 56px holds the logo, the project and the menu button, content starts within 64px, and nothing scrolls sideways", async ({ page }) => {
        await signInWithGitHub(page, "/acme/storefront/logs");
        await expect(page.getByRole("complementary")).toBeHidden();
        const bar = page.getByRole("banner");
        await expect(bar.getByRole("img", { name: "dipper" })).toBeVisible();
        await expect(bar).toContainText("Storefront");
        await expect(menuButton(page)).toBeVisible();
        const box = (await bar.boundingBox())!;
        expect(box.y, "the bar sits at the top").toBe(0);
        expect(box.height, "the bar's height").toBeLessThanOrEqual(56);
        const lines = await Promise.all([bar.getByRole("img", { name: "dipper" }), bar.getByText("Acme / Storefront"), menuButton(page)].map(async (el) => (await el.boundingBox())!));
        for (const line of lines) expect(line.y + line.height, "everything in the bar sits inside it").toBeLessThanOrEqual(box.height);
        const content = (await page.getByRole("main").locator("> *").first().boundingBox())!;
        expect(content.y, "the page's content starts").toBeLessThanOrEqual(64);
        const heading = (await page.getByRole("heading", { name: "Logs", level: 1 }).boundingBox())!;
        expect(heading.y + heading.height, "the area title shows on the first screen").toBeLessThan(viewport.height / 2);

        const overflow = () => page.evaluate(() => document.documentElement.scrollWidth - document.documentElement.clientWidth);
        expect(await overflow(), "closed").toBe(0);
        const sheet = await openMenu(page);
        expect(await overflow(), "open").toBe(0);
        const sideways = await sheet.evaluate((el) =>
          [el, ...el.querySelectorAll("*")]
            .filter((node) => ["auto", "scroll"].includes(getComputedStyle(node).overflowX) && node.scrollWidth > node.clientWidth)
            .map((node) => node.className),
        );
        expect(sideways, "nothing in the sheet scrolls sideways").toEqual([]);
        await sheet.getByRole("button", { name: /switch project/ }).click();
        const panel = page.getByRole("region", { name: "Switch project" });
        await expect(panel).toHaveCSS("scale", "1");
        const panelBox = (await panel.boundingBox())!;
        expect(panelBox.x, "the switcher's panel starts on screen").toBeGreaterThanOrEqual(0);
        expect(panelBox.x + panelBox.width, "the switcher's panel ends on screen").toBeLessThanOrEqual(viewport.width);
      });

      test("the bar reads Acme / Storefront with the org muted and the project strong, and the page drops its own org and project line", async ({ page }) => {
        await signInWithGitHub(page, "/acme/storefront/logs");
        const bar = page.getByRole("banner");
        await expect(bar.getByText("Acme / Storefront")).toBeVisible();
        const look = (el: Locator) => el.evaluate((node) => ({ color: getComputedStyle(node).color, weight: Number(getComputedStyle(node).fontWeight) }));
        const [org, project] = [await look(bar.getByText("Acme", { exact: true })), await look(bar.getByText("Storefront", { exact: true }))];
        const ground = await bar.evaluate((el) => getComputedStyle(el).backgroundColor);
        const [orgContrast, projectContrast] = [await contrast(page, org.color, ground), await contrast(page, project.color, ground)];
        expect(orgContrast, "the org still reads").toBeGreaterThanOrEqual(4.5);
        expect(orgContrast, "the org is muted next to the project").toBeLessThan(projectContrast);
        expect(project.weight, "the project is set heavier than the org").toBeGreaterThan(org.weight);
        await expect(page.getByRole("main").getByText("Acme / Storefront")).toBeHidden();
      });

      test("long org and project names stay on one line before the menu button, the org giving way to an ellipsis first", async ({ page }) => {
        await signInWithGitHub(page, "/acme/storefront/logs");
        const bar = page.getByRole("banner");
        const [org, project] = [bar.getByText("Acme", { exact: true }), bar.getByText("Storefront", { exact: true })];
        await org.evaluate((el) => (el.textContent = "Acme Corporation International Holdings, Logistics and Retail Services Division"));
        await project.evaluate((el) => (el.textContent = "Storefront Web"));
        const title = bar.getByText("Acme Corporation International Holdings, Logistics and Retail Services Division / Storefront Web");
        const [titleBox, buttonBox] = [(await title.boundingBox())!, (await menuButton(page).boundingBox())!];
        expect(titleBox.x + titleBox.width, "the title ends before the menu button").toBeLessThanOrEqual(buttonBox.x);
        expect(titleBox.height, "the title keeps to one line").toBeLessThan(32);
        const clipped = (el: Locator) => el.evaluate((node) => node.scrollWidth > node.clientWidth && getComputedStyle(node).textOverflow === "ellipsis");
        expect(await clipped(bar.getByText("Acme Corporation International Holdings, Logistics and Retail Services Division", { exact: true })), "the org ends in an ellipsis").toBe(true);
        expect(await clipped(bar.getByText("Storefront Web", { exact: true })), "the project shows whole").toBe(false);
      });

      test("every control in the bar, the sheet and the switcher inside it is at least 44 by 44", async ({ page }) => {
        await signInWithGitHub(page, "/acme/storefront/logs");
        const sizes = (scope: Locator) =>
          scope.locator("a[href], button").evaluateAll((els) =>
            els.filter((el) => el.checkVisibility()).map((el) => {
              const { width, height } = el.getBoundingClientRect();
              return { name: (el.getAttribute("aria-label") ?? el.textContent ?? "").trim(), width, height };
            }),
          );
        const small = (list: { width: number; height: number }[]) => list.filter((target) => target.width < 44 || target.height < 44);
        const bar = await sizes(page.getByRole("banner"));
        expect(bar).toHaveLength(1);
        expect(small(bar), "in the bar").toEqual([]);
        const sheet = await openMenu(page);
        const inSheet = await sizes(sheet);
        expect(inSheet.length, "the close button, the switcher, ten areas and Sign out").toBe(13);
        expect(small(inSheet), "in the sheet").toEqual([]);
        await sheet.getByRole("button", { name: /switch project/ }).click();
        const panel = page.getByRole("region", { name: "Switch project" });
        await expect(panel).toHaveCSS("scale", "1");
        const projects = await sizes(panel);
        expect(projects).toHaveLength(3);
        expect(small(projects), "in the switcher").toEqual([]);
      });
    });
  }

  for (const viewport of [{ width: 768, height: 1024 }, { width: 1280, height: 800 }]) {
    test(`at ${viewport.width}px the sidebar replaces the bar and the page keeps its org and project line`, async ({ page }) => {
      await page.setViewportSize(viewport);
      await signInWithGitHub(page, "/acme/storefront/logs");
      await expect(page.getByRole("banner")).toBeHidden();
      await expect(page.getByRole("complementary")).toBeVisible();
      await expect(page.getByRole("main").getByText("Acme / Storefront")).toBeVisible();
    });
  }

  test("the bar, the sidebar and the page's org and project line switch at one width", async ({ page }) => {
    await signInWithGitHub(page, "/acme/storefront/logs");
    const shown = async () => ({
      bar: await page.getByRole("banner").isVisible(),
      sidebar: await page.getByRole("complementary").isVisible(),
      line: await page.getByRole("main").getByText("Acme / Storefront").isVisible(),
    });
    await page.setViewportSize({ width: 767, height: 1024 });
    expect(await shown()).toEqual({ bar: true, sidebar: false, line: false });
    await page.setViewportSize({ width: 768, height: 1024 });
    expect(await shown()).toEqual({ bar: false, sidebar: true, line: true });
  });

  test("the menu button opens a sheet with the switcher, the ten areas and the account, on the current area", async ({ page }) => {
    await signInWithGitHub(page, "/acme/storefront/logs");
    const button = menuButton(page);
    await expect(button).toHaveAttribute("aria-expanded", "false");
    await expect(menuSheet(page)).toBeHidden();

    const sheet = await openMenu(page);
    expect(await button.getAttribute("aria-controls"), "the button names the sheet").toBe(await sheet.getAttribute("id"));
    await expect(sheet.getByRole("button", { name: /switch project/ })).toContainText("Storefront");
    const areas = sheet.getByRole("navigation", { name: "Project" }).getByRole("link");
    await expect(areas).toHaveText(["Dashboards", "Logs", "Events", "Registry", "Drift", "Suggestions", "Chat", "Alerts", "Changelog", "Settings"]);
    const current = areas.filter({ hasText: "Logs" });
    await expect(current).toHaveAttribute("aria-current", "page");
    await expect(areas.and(page.locator("[aria-current]"))).toHaveCount(1);
    await expect(sheet.getByText("Ada Lovelace")).toBeVisible();
    await expect(sheet.getByRole("button", { name: "Sign out" })).toBeVisible();
    expect(await page.evaluate(() => document.elementFromPoint(20, 300)?.closest("dialog") !== null), "a press beside the sheet lands on its backdrop").toBe(true);
  });

  // A screen reader activates the button the way el.click() does, with a click of detail 0.
  for (const how of ["the keyboard", "a scripted click"] as const) {
    test(`opening the sheet by ${how} focuses the current area and shows its focus ring`, async ({ page }) => {
      await signInWithGitHub(page, "/acme/storefront/logs");
      if (how === "the keyboard") {
        await menuButton(page).focus();
        await page.keyboard.press("Enter");
      } else await menuButton(page).evaluate((el: HTMLElement) => el.click());
      await expect(menuSheet(page).getByRole("link", { name: "Logs" })).toBeFocused();
      expect(await focusVisible(page)).toEqual(['a "Logs"']);
    });
  }

  const KEY_CLOSES = {
    "Escape": (page: Page) => page.keyboard.press("Escape"),
    "Enter on the close button": async (page: Page) => {
      await menuSheet(page).getByRole("button", { name: "Close menu" }).focus();
      await page.keyboard.press("Enter");
    },
    "Enter on an area": async (page: Page) => {
      await menuSheet(page).getByRole("link", { name: "Alerts" }).focus();
      await page.keyboard.press("Enter");
    },
  };

  for (const [name, close] of Object.entries(KEY_CLOSES)) {
    test(`after a keyboard open, ${name} gives focus back to the menu button with its focus ring`, async ({ page }) => {
      await signInWithGitHub(page, "/acme/storefront/logs");
      await menuButton(page).focus();
      await page.keyboard.press("Enter");
      await expect(menuSheet(page).getByRole("link", { name: "Logs" })).toBeFocused();
      await close(page);
      await expect(menuSheet(page)).toBeHidden();
      await expect(menuButton(page)).toBeFocused();
      expect(await focusVisible(page)).toEqual(['button "Menu"']);
    });
  }

  for (const how of ["click", "tap"] as const) {
    test.describe(how, () => {
      test.use({ hasTouch: how === "tap" });

      const press = (target: Locator) => (how === "tap" ? target.tap() : target.click());

      test("opening the sheet moves focus into it and draws no focus ring", async ({ page }) => {
        await signInWithGitHub(page, "/acme/storefront/logs");
        const sheet = await openMenu(page, how);
        expect(await sheet.evaluate((el) => el.contains(document.activeElement)), "focus is in the sheet").toBe(true);
        expect(await focusVisible(page)).toEqual([]);
      });

      const PRESS_CLOSES = {
        "the close button": async (page: Page) => press(menuSheet(page).getByRole("button", { name: "Close menu" })),
        "a press outside the sheet": async (page: Page) => (how === "tap" ? page.touchscreen.tap(20, 300) : page.mouse.click(20, 300)),
        "choosing the current area": async (page: Page) => press(menuSheet(page).getByRole("link", { name: "Logs" })),
      };
      const CLOSES = { "Escape": async (page: Page) => page.keyboard.press("Escape"), ...PRESS_CLOSES };

      for (const [name, close] of Object.entries(CLOSES)) {
        test(`${name} closes the sheet and gives focus back to the menu button`, async ({ page }) => {
          await signInWithGitHub(page, "/acme/storefront/logs");
          await openMenu(page, how);
          await close(page);
          await expect(menuSheet(page)).toBeHidden();
          await expect(menuButton(page)).toHaveAttribute("aria-expanded", "false");
          await expect(menuButton(page)).toBeFocused();
          await expect(page).toHaveURL("/acme/storefront/logs");
          expect(await focusVisible(page), "a ring only after a key press").toEqual(name === "Escape" ? ['button "Menu"'] : []);
        });
      }

      for (const [name, close] of Object.entries(PRESS_CLOSES)) {
        test(`after a keyboard open, ${name} gives focus back to the menu button with no focus ring`, async ({ page }) => {
          await signInWithGitHub(page, "/acme/storefront/logs");
          await menuButton(page).focus();
          await page.keyboard.press("Enter");
          await expect(menuSheet(page).getByRole("link", { name: "Logs" })).toBeFocused();
          await close(page);
          await expect(menuSheet(page)).toBeHidden();
          await expect(menuButton(page)).toBeFocused();
          expect(await focusVisible(page)).toEqual([]);
        });
      }

      test("choosing an area in the sheet opens it, closes the sheet and gives focus back to the menu button", async ({ page }) => {
        await signInWithGitHub(page, "/acme/storefront/logs");
        const sheet = await openMenu(page, how);
        await press(sheet.getByRole("link", { name: "Alerts" }));
        await expect(page).toHaveURL("/acme/storefront/alerts");
        await expect(page.getByRole("heading", { name: "Alerts", level: 1 })).toBeVisible();
        await expect(sheet).toBeHidden();
        await expect(menuButton(page)).toBeFocused();
        expect(await focusVisible(page)).toEqual([]);

        await openMenu(page, how);
        await expect(sheet.getByRole("link", { name: "Alerts" }), "the mark follows the route").toHaveAttribute("aria-current", "page");
        await expect(sheet.getByRole("link", { name: "Logs" })).not.toHaveAttribute("aria-current");
      });
    });
  }

  test("a route change behind the sheet closes it", async ({ page }) => {
    await signInWithGitHub(page, "/acme/storefront/logs");
    await (await openMenu(page)).getByRole("link", { name: "Chat" }).click();
    await expect(page).toHaveURL("/acme/storefront/chat");
    await openMenu(page);
    await page.goBack();
    await expect(page).toHaveURL("/acme/storefront/logs");
    await expect(menuSheet(page)).toBeHidden();
    await expect(menuButton(page)).toHaveAttribute("aria-expanded", "false");
    await expect(menuButton(page)).toBeFocused();
    expect(await focusVisible(page)).toEqual([]);
  });

  test("the switcher in the sheet changes project, and the bar and the sheet follow", async ({ page }) => {
    await signInWithGitHub(page, "/acme/storefront/logs");
    const sheet = await openMenu(page);
    await sheet.getByRole("button", { name: /switch project/ }).click();
    await page.getByRole("region", { name: "Switch project" }).getByRole("link", { name: "Payments API" }).click();
    await expect(page).toHaveURL("/acme/payments/logs");
    await expect(sheet).toBeHidden();
    await expect(page.getByRole("banner")).toContainText("Payments API");
    await openMenu(page);
    await expect(sheet.getByRole("button", { name: /switch project/ })).toContainText("Payments API");
    await expect(sheet.getByRole("link", { name: "Logs" })).toHaveAttribute("href", "/acme/payments/logs");
  });

  for (const how of ["click", "keyboard"] as const) {
    test(`a failed sign-out by ${how} in the sheet keeps it open with focus in it, and shows the message under the button`, async ({ page }) => {
      await signInWithGitHub(page, "/acme/storefront/dashboards");
      await page.route("**/v1/auth/logout", (route) => route.fulfill({ status: 500, body: "" }));
      const sheet = await openMenu(page);
      const button = sheet.getByRole("button", { name: "Sign out" });
      if (how === "click") await button.click();
      else {
        await button.focus();
        await page.keyboard.press("Enter");
      }
      const alert = sheet.getByRole("alert");
      await expect(alert).toHaveText("Sign out failed. Try again.");
      await expect(sheet).toBeVisible();
      await expect(page).toHaveURL("/acme/storefront/dashboards");
      const [message, under] = [(await alert.boundingBox())!, (await button.boundingBox())!];
      expect(message.y, "the message sits below the button").toBeGreaterThanOrEqual(under.y + under.height);
      expect(message.y + message.height, "the message shows inside the sheet").toBeLessThanOrEqual(844);
      expect(await sheet.evaluate((el) => el.contains(document.activeElement)), "focus stays in the sheet").toBe(true);
      if (how === "keyboard") {
        await expect(button).toBeFocused();
        expect(await focusVisible(page)).toEqual(['button "Sign out"']);
      }
    });
  }

  test("a second press on Sign out while it is signing out sends no second request", async ({ page }) => {
    await signInWithGitHub(page, "/acme/storefront/dashboards");
    let requests = 0;
    let answer!: () => void;
    const answered = new Promise<void>((resolve) => (answer = resolve));
    await page.route("**/v1/auth/logout", async (route) => {
      requests++;
      await answered;
      await route.fulfill({ status: 500, body: "" });
    });
    const sheet = await openMenu(page);
    const button = sheet.getByRole("button", { name: "Sign out" });
    await button.click();
    await expect.poll(() => requests).toBe(1);
    await expect(button, "the button reads as unavailable while it waits").toHaveAttribute("aria-disabled", "true");
    await button.click({ force: true });
    await page.waitForTimeout(300);
    expect(requests).toBe(1);
    answer();
    await expect(sheet.getByRole("alert")).toHaveText("Sign out failed. Try again.");
    await expect(button).not.toHaveAttribute("aria-disabled");
  });

  test("the page behind the open sheet does not scroll, and the bar stays on top of a scrolled page", async ({ page }) => {
    await signInWithGitHub(page, "/acme/storefront/logs");
    await page.getByRole("main").evaluate((main) => {
      const longPage = main.appendChild(document.createElement("div"));
      longPage.style.height = "3000px";
    });
    const scrolled = () => page.evaluate(() => scrollY);
    await openMenu(page);
    await page.mouse.move(20, 400);
    await page.mouse.wheel(0, 600);
    await page.waitForTimeout(300);
    expect(await scrolled(), "open").toBe(0);
    await page.keyboard.press("Escape");
    await expect(menuSheet(page)).toBeHidden();
    await page.mouse.move(20, 400);
    await page.mouse.wheel(0, 600);
    await expect.poll(scrolled, { message: "closed" }).toBeGreaterThan(0);
    expect((await page.getByRole("banner").boundingBox())!.y, "the bar after a scroll").toBe(0);
    await openMenu(page);
    await expect(menuSheet(page).getByRole("link", { name: "Logs" }), "the sheet opens over a scrolled page").toBeInViewport();
  });

  test("turning the phone to a width with the sidebar closes the sheet and leaves the page usable", async ({ page }) => {
    await signInWithGitHub(page, "/acme/storefront/logs");
    await openMenu(page);
    await page.setViewportSize({ width: 844, height: 390 });
    await expect(menuSheet(page)).toBeHidden();
    await expect(page.getByRole("banner")).toBeHidden();
    const sidebar = page.getByRole("complementary");
    await expect(sidebar).toBeVisible();
    await expect(page.getByRole("main"), "focus leaves the hidden menu button for the page").toBeFocused();
    expect(await focusVisible(page)).toEqual([]);
    await sidebar.getByRole("link", { name: "Events" }).click();
    await expect(page).toHaveURL("/acme/storefront/events");
  });

  const SHEET_CLOSES = {
    "Escape twice": async (page: Page) => {
      await page.keyboard.press("Escape");
      await expect(page.getByRole("region", { name: "Switch project" })).toBeHidden();
      await page.keyboard.press("Escape");
    },
    "turning the phone to a width with the sidebar": (page: Page) => page.setViewportSize({ width: 844, height: 390 }),
  };

  for (const [name, close] of Object.entries(SHEET_CLOSES)) {
    test(`${name} closes the switcher in the sheet along with the sheet`, async ({ page }) => {
      await signInWithGitHub(page, "/acme/storefront/logs");
      const sheet = await openMenu(page);
      await sheet.getByRole("button", { name: /switch project/ }).click();
      await expect(page.getByRole("region", { name: "Switch project" })).toBeVisible();
      await close(page);
      await expect(sheet).toBeHidden();
      const panel = page.locator("dialog [popover]");
      await expect.poll(() => panel.evaluate((el) => el.matches(":popover-open")), { message: "the panel is closed" }).toBe(false);
      await expect(page.locator("dialog button[popovertarget]")).toHaveAttribute("aria-expanded", "false");
    });
  }

  test("the switcher in the sheet opens its panel under its own button even when the sidebar's switcher is on screen too", async ({ page }) => {
    await signInWithGitHub(page, "/acme/storefront/logs");
    const sheet = await openMenu(page);
    await page.locator("aside").evaluate((el) => (el.style.display = "flex"));
    const trigger = sheet.getByRole("button", { name: /switch project/ });
    await trigger.click();
    const panel = page.getByRole("region", { name: "Switch project" });
    await expect(panel).toHaveCSS("scale", "1");
    const [button, below] = [(await trigger.boundingBox())!, (await panel.boundingBox())!];
    expect(below.x, "the panel lines up with the button").toBeCloseTo(button.x, 0);
    expect(below.y, "the panel opens just under the button").toBeGreaterThanOrEqual(button.y + button.height);
    expect(below.y, "the panel opens just under the button").toBeLessThan(button.y + button.height + 8);
  });

  test.describe("motion", () => {
    const record = (page: Page) =>
      page.evaluate(() => {
        const sheet = document.querySelector("dialog")!;
        const frames: SheetFrame[] = [];
        window.sheetFrames = frames;
        const sample = () => {
          frames.push({
            left: sheet.getBoundingClientRect().left,
            shown: sheet.checkVisibility(),
            backdrop: Number(getComputedStyle(sheet, "::backdrop").opacity),
            endsMs: sheet.getAnimations().map((animation) => Number(animation.effect?.getComputedTiming().endTime)),
          });
          if (frames.length < 60) requestAnimationFrame(sample);
        };
        requestAnimationFrame(sample);
      });
    const recorded = async (page: Page) => {
      await page.waitForFunction(() => window.sheetFrames.length >= 60);
      return page.evaluate(() => window.sheetFrames);
    };
    const settledLeft = (page: Page) =>
      page.locator("dialog").evaluate(async (el) => {
        await Promise.allSettled(el.getAnimations().map((animation) => animation.finished));
        return el.getBoundingClientRect().left;
      });
    // Catches the sheet's transitions as it opens or starts closing, before any frame is drawn, and
    // measures the sheet halfway through them, so a slow frame rate cannot skip past the motion.
    const catchTransitions = (page: Page) =>
      page.evaluate(() => {
        const sheet = document.querySelector("dialog")!;
        window.sheetHalfways = [];
        // The sheet moves and its backdrop fades: WebKit does not say which transition is the
        // backdrop's, so each is told by its property.
        new MutationObserver(() => {
          // Reading the style starts the transitions the change calls for, now rather than at the next frame.
          void getComputedStyle(sheet).translate;
          void getComputedStyle(sheet, "::backdrop").opacity;
          const transitions = document.getAnimations().filter((a): a is CSSTransition => a instanceof CSSTransition && (a.effect as KeyframeEffect | null)?.target === sheet);
          if (!transitions.length) return;
          const timings = transitions.map((t) => ({ property: t.transitionProperty, ms: Number(t.effect!.getComputedTiming().duration), at: t.currentTime }));
          for (const [i, t] of transitions.entries()) {
            t.pause();
            t.currentTime = timings[i]!.ms / 2;
          }
          window.sheetHalfways.push({
            transitions: timings.map(({ property, ms }) => ({ property, ms })),
            shown: sheet.checkVisibility(),
            left: sheet.getBoundingClientRect().left,
            backdrop: Number(getComputedStyle(sheet, "::backdrop").opacity),
          });
          for (const [i, t] of transitions.entries()) {
            t.currentTime = timings[i]!.at ?? 0;
            t.play();
          }
        }).observe(sheet, { attributeFilter: ["open", "data-closing"] });
      });
    const halfways = (page: Page) => page.evaluate(() => window.sheetHalfways.splice(0));

    test("the sheet slides in and out and its backdrop fades, each in a quarter second or less", async ({ page }) => {
      await signInWithGitHub(page, "/acme/storefront/logs");
      await catchTransitions(page);
      await menuButton(page).click();
      const openLeft = await settledLeft(page);
      const width = page.viewportSize()!.width;
      const [opening] = await halfways(page);
      expect(opening?.transitions.map((t) => t.property).sort(), "opening moves the sheet and fades its backdrop").toEqual(["opacity", "translate"]);
      expect(opening!.left, "halfway in, the sheet is still sliding in").toBeGreaterThan(openLeft);
      expect(opening!.left, "halfway in, the sheet is on screen").toBeLessThan(width);
      expect(opening!.backdrop, "halfway in, the backdrop is fading in").toBeGreaterThan(0);
      expect(opening!.backdrop, "halfway in, the backdrop is fading in").toBeLessThan(1);
      expect(opening!.transitions.filter((t) => t.ms > 250), "opening takes a quarter second or less").toEqual([]);

      await page.keyboard.press("Escape");
      await expect(menuSheet(page)).toBeHidden();
      const [closing] = await halfways(page);
      expect(closing?.transitions.map((t) => t.property).sort(), "closing moves the sheet and fades its backdrop").toEqual(["opacity", "translate"]);
      expect(closing!.shown, "the sheet slides out before it hides").toBe(true);
      expect(closing!.left, "halfway out, the sheet is sliding away").toBeGreaterThan(openLeft);
      expect(closing!.left, "halfway out, the sheet is on screen").toBeLessThan(width);
      expect(closing!.backdrop, "halfway out, the backdrop is fading out").toBeGreaterThan(0);
      expect(closing!.backdrop, "halfway out, the backdrop is fading out").toBeLessThan(1);
      expect(closing!.transitions.filter((t) => t.ms > 250), "closing takes a quarter second or less").toEqual([]);
      await expect(menuButton(page)).toBeFocused();
    });

    test.describe("reduced", () => {
      test.use({ reducedMotion: "reduce" });

      test("the sheet opens and closes with no frame in between", async ({ page }) => {
        await signInWithGitHub(page, "/acme/storefront/logs");
        await record(page);
        await menuButton(page).click();
        const openLeft = await settledLeft(page);
        const between = (frames: SheetFrame[]) => frames.filter((frame) => frame.shown && (frame.left !== openLeft || frame.backdrop !== 1));
        expect(between(await recorded(page)), "opening").toEqual([]);

        await record(page);
        await page.keyboard.press("Escape");
        await expect(menuSheet(page)).toBeHidden();
        const closing = await recorded(page);
        expect(closing.some((frame) => !frame.shown), "the sheet hides").toBe(true);
        expect(between(closing), "closing").toEqual([]);
        await expect(menuButton(page)).toBeFocused();
      });
    });
  });
});

type SheetFrame = { left: number; shown: boolean; backdrop: number; endsMs: number[] };
type SheetHalfway = { transitions: { property: string; ms: number }[]; shown: boolean; left: number; backdrop: number };

declare global {
  interface Window {
    sheetFrames: SheetFrame[];
    sheetHalfways: SheetHalfway[];
  }
}

for (const colorScheme of ["light", "dark"] as const) {
  for (const [layout, viewport] of [["sidebar", { width: 1280, height: 720 }], ["sheet", { width: 390, height: 844 }]] as const) {
    test.describe(`${colorScheme} current marks in the ${layout}`, () => {
      test.use({ colorScheme, reducedMotion: "reduce", viewport });

      test("the current area is set heavier with no side bar, and the current project carries a check at 3:1 against the ground and the hover fill", async ({ page }) => {
        await signInWithGitHub(page, "/acme/storefront/logs");
        if (layout === "sheet") await openMenu(page);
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
        const weight = (el: Locator) => el.evaluate((node) => Number(getComputedStyle(node).fontWeight));
        expect(await weight(area), "the current area is set heavier than the others, so it is not marked by color alone").toBeGreaterThan(await weight(other));
        for (const link of [area, other]) {
          expect(await link.evaluate((el) => getComputedStyle(el, "::before").content), "no area has a side bar").toBe("none");
        }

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
}

test("a pending Sign out under the mouse looks as it does with the mouse away", async ({ page }) => {
  await signInWithGitHub(page, "/acme/storefront/dashboards");
  let answer!: () => void;
  const answered = new Promise<void>((resolve) => (answer = resolve));
  await page.route("**/v1/auth/logout", async (route) => {
    await answered;
    await route.fulfill({ status: 500, body: "" });
  });
  const button = page.getByRole("complementary").getByRole("button", { name: "Sign out" });
  const look = () =>
    button.evaluate(async (el) => {
      await new Promise((resolve) => requestAnimationFrame(() => requestAnimationFrame(resolve)));
      await Promise.allSettled(el.getAnimations().map((animation) => animation.finished));
      const style = getComputedStyle(el);
      return { background: style.backgroundColor, color: style.color };
    });
  await button.click();
  await expect(button).toHaveAttribute("aria-disabled", "true");
  const hovered = await look();
  await page.mouse.move(0, 0);
  expect(hovered).toEqual(await look());
  answer();
});

test.describe("touch screen at 1024 by 768", () => {
  test.use({ viewport: { width: 1024, height: 768 }, hasTouch: true });

  test("the sidebar's area links keep the height and text size they have with a mouse", async ({ page, browser }) => {
    const links = async (on: Page, url: string) => {
      await signInWithGitHub(on, url);
      const coarse = await on.evaluate(() => matchMedia("(pointer: coarse)").matches);
      const sizes = await on.getByRole("complementary").getByRole("link").evaluateAll((els) => els.map((el) => [el.getBoundingClientRect().height, getComputedStyle(el).fontSize]));
      return { coarse, sizes };
    };
    const touch = await links(page, "/acme/storefront/logs");
    const context = await browser.newContext({ hasTouch: false });
    const mouse = await links(await context.newPage(), page.url());
    await context.close();
    expect([touch.coarse, mouse.coarse], "a coarse pointer on the touch screen, a fine one with the mouse").toEqual([true, false]);
    expect(touch.sizes).toEqual(mouse.sizes);
  });
});
