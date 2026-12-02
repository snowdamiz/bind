import { expect, type APIRequestContext, type Page } from "@playwright/test";

export function uniqueEmail(label: string): string {
  return `${label}-${Date.now()}-${Math.random().toString(36).slice(2, 8)}@example.com`;
}

export async function latestLink(request: APIRequestContext, email: string): Promise<string> {
  let url = "";
  await expect
    .poll(async () => {
      const mails = (await (await request.get(`/__fixture/outbox?to=${encodeURIComponent(email)}`)).json()) as { url: string }[];
      url = mails.at(-1)?.url ?? "";
      return url;
    }, { message: "the fixture outbox holds a sign-in link" })
    .not.toBe("");
  return url;
}

export async function signInWithGitHub(page: Page, path: string): Promise<void> {
  await page.goto(path);
  await page.getByRole("link", { name: "Continue with GitHub" }).click();
  await expect(page.getByRole("main")).toBeVisible();
}

export function switcher(page: Page) {
  return page.getByRole("button", { name: /switch project/ });
}

type Walk = { seen: WeakSet<Element>; left: Set<Element> };

// Tabs through the whole page, element by element, and returns every stop a keyboard user
// cannot see: one with no outline, the design system's focus ring (design/utilities.css),
// or one that another element covers at its centre, such as a sticky header over a skip
// link. It also fails unless the walk reached every visible link, button and field.
export async function stopsWithoutFocusIndicator(page: Page, browserName: string): Promise<string[]> {
  const key = browserName === "webkit" ? "Alt+Tab" : "Tab";
  const controls = await page.evaluate(() => {
    const all = [...document.querySelectorAll("a[href], button:not(:disabled), input:not([type=hidden]):not(:disabled)")];
    const left = new Set(all.filter((el) => el.checkVisibility({ visibilityProperty: true })));
    (window as unknown as { walk: Walk }).walk = { seen: new WeakSet(), left };
    return left.size;
  });
  const problems: string[] = [];
  for (let i = 0; i < controls + 5; i++) {
    await page.keyboard.press(key);
    const stop = await page.evaluate(() => {
      const walk = (window as unknown as { walk: Walk }).walk;
      const el = document.activeElement;
      if (!el || el === document.body || walk.seen.has(el)) return null;
      walk.seen.add(el);
      walk.left.delete(el);
      const style = getComputedStyle(el);
      const box = el.getClientRects()[0] ?? el.getBoundingClientRect();
      const hit = document.elementFromPoint(box.left + box.width / 2, box.top + box.height / 2);
      return {
        name: `${el.tagName.toLowerCase()} "${(el.textContent ?? "").trim().slice(0, 40)}"`,
        outlined: style.outlineStyle !== "none" && parseFloat(style.outlineWidth) > 0,
        coveredBy: hit && el.contains(hit) ? null : hit ? `${hit.tagName.toLowerCase()} "${(hit.getAttribute("alt") ?? hit.textContent ?? "").trim().slice(0, 40)}"` : "nothing",
      };
    });
    if (!stop) break;
    if (!stop.outlined) problems.push(`${stop.name} shows no outline`);
    if (stop.coveredBy) problems.push(`${stop.name} is covered by ${stop.coveredBy}`);
  }
  const unreached = await page.evaluate(() =>
    [...(window as unknown as { walk: Walk }).walk.left].map((el) => `${el.tagName.toLowerCase()} "${(el.textContent ?? "").trim().slice(0, 40)}"`),
  );
  expect(unreached, "the tab order reaches every visible link, button and field").toEqual([]);
  return problems;
}
