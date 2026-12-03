import { spawnSync } from "node:child_process";
import { mkdtempSync, readFileSync, rmSync } from "node:fs";
import { tmpdir } from "node:os";
import { join as joinPath } from "node:path";
import { fileURLToPath } from "node:url";
import AxeBuilder from "@axe-core/playwright";
import { expect, test, type Locator, type Page } from "@playwright/test";
import { stopsWithoutFocusIndicator } from "../../e2e/helpers.ts";
import { WAITLIST_DIST, WAITLIST_FORM_ID, WAITLIST_SITE_URL } from "../../playwright.config.ts";
import { FORMSPREE, WAITLIST_HREF } from "../src/waitlist.ts";
import { hero, PHONE, settled } from "./helpers.ts";

// These tests run against two builds: site/dist, the default build with no form ID, served at the
// project's baseURL, and WAITLIST_DIST, built with WAITLIST_FORM_ID and served at WAITLIST_SITE_URL.
const ENDPOINT = `${FORMSPREE}/f/${WAITLIST_FORM_ID}`;
const withForm = (path = "/") => `${WAITLIST_SITE_URL}${path}`;
const builds = { plain: fileURLToPath(new URL("../dist/", import.meta.url)), open: WAITLIST_DIST };
const built = (build: keyof typeof builds, page: string) => readFileSync(joinPath(builds[build], page), "utf8");

const waitlist = (page: Page) => page.getByRole("region", { name: "Be first to connect a repo." });
const email = (page: Page) => waitlist(page).getByRole("textbox", { name: "Email" });
const join = (page: Page) => waitlist(page).getByRole("button", { name: "Join the waitlist" });
const NOTE = "Launch updates only. You'll finish on Formspree, which stores your email.";
const INTRO = { open: "dipper is in development. Leave your email and we'll tell you when it opens.", closed: "dipper is in development and not open yet." };

function csp(html: string): Record<string, string> {
  const policy = /http-equiv="content-security-policy" content="([^"]+)"/.exec(html)?.[1] ?? "";
  return Object.fromEntries(
    policy
      .split(";")
      .map((d) => d.trim().split(/\s+/))
      .filter(([name]) => name)
      .map(([name, ...values]) => [name, values.join(" ")]),
  );
}

// Aborts and records every request bound off this machine. A test answers Formspree itself with a
// page route, which Playwright tries before this context route.
async function offline(page: Page) {
  const left: string[] = [];
  await page.context().route(
    (url) => url.hostname !== "127.0.0.1",
    (route) => {
      left.push(route.request().url());
      return route.abort();
    },
  );
  return left;
}

test("a form ID adds Formspree to form-action, and changes nothing else in either page's CSP", () => {
  for (const page of ["index.html", "credits/index.html"]) {
    const plain = csp(built("plain", page));
    const open = csp(built("open", page));
    expect(plain["form-action"], page).toBe("'self'");
    expect(open["form-action"], page).toBe(`'self' ${FORMSPREE}`);
    expect({ ...open, "form-action": "'self'" }, page).toEqual(plain);
  }
});

test("with a form ID the only other origin the built page names is the form's endpoint", () => {
  const html = built("open", "index.html").replace(/<link rel="canonical"[^>]*>/g, "");
  expect([...html.matchAll(/\b(?:src|href|srcset|action)="(https?:[^"]+)"/g)].map((m) => m[1])).toEqual([ENDPOINT]);
});

test("an ID that is not a bare Formspree form ID stops the build, and the log does not repeat it", () => {
  const value = "https://formspree.io/f/abcd1234";
  const out = mkdtempSync(joinPath(tmpdir(), "dipper-waitlist-"));
  try {
    const run = spawnSync(fileURLToPath(new URL("../../node_modules/.bin/astro", import.meta.url)), ["build", "--root", "site", "--outDir", out], {
      cwd: fileURLToPath(new URL("../../", import.meta.url)),
      env: { ...process.env, PUBLIC_WAITLIST_FORM_ID: value },
      encoding: "utf8",
    });
    const log = `${run.stdout}${run.stderr}`;
    expect(run.status, log).not.toBe(0);
    expect(log).toContain("PUBLIC_WAITLIST_FORM_ID must be only the letters and digits");
    expect(log).not.toContain("abcd1234");
  } finally {
    rmSync(out, { recursive: true, force: true });
  }
});

test("with a form ID every call to action, on both pages, leads to the one email-only form", async ({ page }) => {
  await page.goto(withForm());
  const form = page.locator("form");
  await expect(form).toHaveCount(1);
  await expect(form).toHaveAttribute("action", ENDPOINT);
  await expect(form).toHaveAttribute("method", "post");
  await expect(page.locator("#waitlist form")).toHaveCount(1);
  await expect(form.locator("input, select, textarea")).toHaveCount(1);
  for (const [name, value] of [["type", "email"], ["name", "email"], ["autocomplete", "email"], ["required", ""]] as const) {
    await expect(email(page), name).toHaveAttribute(name, value);
  }
  await expect(email(page)).toHaveAccessibleDescription(NOTE);
  await expect(waitlist(page).getByText(INTRO.open, { exact: true })).toBeVisible();
  await expect(page.getByText(INTRO.closed)).toHaveCount(0);
  await expect(page.getByText("The waitlist opens soon.")).toHaveCount(0);
  await expect(page.getByRole("banner").getByRole("link", { name: "Waitlist", exact: true })).toBeVisible();
  await expect(hero(page).getByRole("link", { name: "Join the waitlist", exact: true })).toBeVisible();
  const links = page.getByRole("link", { name: /waitlist/i });
  expect(await links.count()).toBe(2);
  for (const link of await links.all()) await expect(link).toHaveAttribute("href", WAITLIST_HREF);

  await page.goto(withForm("/credits/"));
  await page.getByRole("banner").getByRole("link", { name: "Waitlist", exact: true }).click();
  await expect(page).toHaveURL(withForm(WAITLIST_HREF));
  await expect(email(page)).toBeInViewport();
});

async function inViewUnderHeader(page: Page, part: Locator) {
  const header = (await page.getByRole("banner").boundingBox())!;
  const box = await part.boundingBox();
  return Boolean(box && box.y >= header.y + header.height && box.y + box.height <= page.viewportSize()!.height);
}

const states = [
  { name: "with a form ID", url: withForm(), cta: "Join the waitlist", shows: "the email field and its button", target: (page: Page) => [email(page), join(page)] },
  { name: "without one", url: "/", cta: "Waitlist opens soon", shows: "the line that says it opens soon", target: (page: Page) => [waitlist(page).getByText("The waitlist opens soon.", { exact: true })] },
];

for (const viewport of [PHONE, { width: 320, height: 568 }]) {
  test.describe(`phone at ${viewport.width}x${viewport.height}`, () => {
    test.use({ viewport });

    for (const build of states) {
      test(`the header's, the hero's and the menu's calls to action each bring the waitlist's heading and ${build.shows} into view under the header, ${build.name}`, async ({ page }) => {
        const menu = page.getByRole("navigation", { name: "Menu" });
        const presses = [
          () => page.getByRole("banner").getByRole("link", { name: "Waitlist", exact: true }).click(),
          () => hero(page).getByRole("link", { name: build.cta, exact: true }).click(),
          async () => {
            await page.getByRole("banner").getByRole("button", { name: "Menu" }).click();
            await menu.getByRole("link", { name: "Waitlist", exact: true }).click();
          },
        ];
        for (const press of presses) {
          await page.goto(build.url);
          await settled(page);
          await press();
          await expect(page).toHaveURL(/\/#waitlist$/);
          await expect(menu).toBeHidden();
          for (const part of [waitlist(page).getByRole("heading", { level: 2 }), ...build.target(page)]) {
            await expect.poll(() => inViewUnderHeader(page, part), `${await part.textContent()} in view`).toBe(true);
          }
        }
      });
    }
  });
}

test("the browser holds back an empty or malformed address, and sends nothing", async ({ page }) => {
  const left = await offline(page);
  await page.goto(withForm());
  await join(page).click();
  await expect(email(page)).toBeFocused();
  expect(await email(page).evaluate((el: HTMLInputElement) => el.validity.valueMissing)).toBe(true);
  await email(page).fill("ada.example.com");
  await email(page).blur();
  await join(page).click();
  await expect(email(page)).toBeFocused();
  expect(await email(page).evaluate((el: HTMLInputElement) => el.validity.typeMismatch)).toBe(true);
  await expect(page).toHaveURL(withForm());
  expect(left).toEqual([]);
});

for (const javaScriptEnabled of [true, false]) {
  test.describe(javaScriptEnabled ? "with JavaScript" : "without JavaScript", () => {
    test.use({ javaScriptEnabled });

    test("a valid address is posted to the Formspree form as its one email field, under the page's CSP, and nowhere else", async ({ page }) => {
      const left = await offline(page);
      const posts: { method: string; url: string; type: string | undefined; body: string | null }[] = [];
      await page.route(`${FORMSPREE}/**`, (route) => {
        const request = route.request();
        posts.push({ method: request.method(), url: request.url(), type: request.headers()["content-type"], body: request.postData() });
        return route.fulfill({ contentType: "text/html", body: "<!doctype html><title>Thanks</title><p>Thanks</p>" });
      });
      await page.goto(withForm());
      await email(page).fill("ada@example.com");
      await join(page).click();
      await expect(page).toHaveURL(ENDPOINT);
      expect(posts).toEqual([{ method: "POST", url: ENDPOINT, type: "application/x-www-form-urlencoded", body: "email=ada%40example.com" }]);
      expect(left).toEqual([]);
    });
  });
}

for (const colorScheme of ["light", "dark"] as const) {
  for (const viewport of [{ width: 1440, height: 900 }, PHONE]) {
    test(`with a form ID the page passes axe, at ${viewport.width}x${viewport.height} in ${colorScheme}`, async ({ page }) => {
      await page.emulateMedia({ colorScheme });
      await page.setViewportSize(viewport);
      await page.goto(withForm());
      await settled(page);
      const { violations } = await new AxeBuilder({ page }).withTags(["wcag2a", "wcag2aa", "wcag21a", "wcag21aa", "wcag22aa", "best-practice"]).analyze();
      expect(violations.map((v) => `${v.id}: ${v.nodes.map((n) => n.target.join(" ")).join(", ")}`)).toEqual([]);
    });
  }
}

for (const viewport of [{ width: 1440, height: 900 }, PHONE]) {
  test(`with a form ID every keyboard stop shows a whole focus indicator on top, the field and its button included, at ${viewport.width}x${viewport.height}`, async ({ page, browserName }) => {
    await page.setViewportSize(viewport);
    await page.goto(withForm());
    await settled(page);
    expect(await stopsWithoutFocusIndicator(page, browserName)).toEqual([]);
  });
}

test("with a form ID nothing scrolls sideways on a 320px phone", async ({ page }) => {
  await page.setViewportSize({ width: 320, height: 568 });
  await page.goto(withForm());
  await settled(page);
  expect(await page.evaluate(() => document.documentElement.scrollWidth - document.documentElement.clientWidth)).toBe(0);
});
