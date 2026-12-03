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

export function menuButton(page: Page) {
  return page.getByRole("banner").getByRole("button", { name: "Menu" });
}

export function menuSheet(page: Page) {
  return page.getByRole("dialog", { name: "Menu" });
}

export async function openMenu(page: Page, how: "click" | "tap" = "click") {
  const button = menuButton(page);
  await (how === "tap" ? button.tap() : button.click());
  const sheet = menuSheet(page);
  await expect(sheet).toBeVisible();
  await expect(button).toHaveAttribute("aria-expanded", "true");
  // Mid-slide, sizes read through the moving transform are off by float rounding, such as 43.99997 for 44.
  await sheet.evaluate((el) => Promise.allSettled(el.getAnimations().map((animation) => animation.finished)));
  return sheet;
}

// An undrawn match counts too. WebKit hands it on to whatever a script focuses next, which draws it.
export function focusVisible(page: Page): Promise<string[]> {
  return page.evaluate(() =>
    [...document.querySelectorAll(":focus-visible")].map((el) => {
      const style = getComputedStyle(el);
      const drawn = style.outlineStyle !== "none" && parseFloat(style.outlineWidth) > 0;
      return `${el.tagName.toLowerCase()} "${(el.getAttribute("aria-label") ?? el.textContent ?? "").trim().slice(0, 40)}"${drawn ? "" : " with no ring"}`;
    }),
  );
}

type Walk = { seen: WeakSet<Element>; left: Set<Element> };

declare global {
  interface Window {
    walk: Walk;
  }
}

export async function stopsWithoutFocusIndicator(page: Page, browserName: string, scope = ":root", direction: "forward" | "backward" = "forward"): Promise<string[]> {
  const key = `${browserName === "webkit" ? "Alt+" : ""}${direction === "backward" ? "Shift+" : ""}Tab`;
  const controls = await page.evaluate((scope) => {
    const all = [...document.querySelector(scope)!.querySelectorAll("a[href], button:not(:disabled), input:not([type=hidden]):not(:disabled)")];
    const left = new Set(all.filter((el) => el.checkVisibility({ visibilityProperty: true })));
    window.walk = { seen: new WeakSet(), left };
    return left.size;
  }, scope);
  const problems: string[] = [];
  for (let i = 0; i < controls + 5; i++) {
    await page.keyboard.press(key);
    // WebKit on Linux can scroll the focused control into view a frame or two after focus moves, so
    // each stop is measured once it has held still for two frames.
    await page.evaluate(async () => {
      const where = () => {
        const r = document.activeElement?.getBoundingClientRect();
        return r ? `${r.left} ${r.top}` : "";
      };
      for (let last = where(), still = 0, frame = 0; still < 2 && frame < 30; frame++) {
        await new Promise((resolve) => requestAnimationFrame(resolve));
        const now = where();
        still = now === last ? still + 1 : 0;
        last = now;
      }
    });
    const stop = await page.evaluate(() => {
      const walk = window.walk;
      const el = document.activeElement;
      if (el === document.body) return "browser";
      if (!el || walk.seen.has(el)) return null;
      walk.seen.add(el);
      walk.left.delete(el);
      const style = getComputedStyle(el);
      const box = el.getClientRects()[0] ?? el.getBoundingClientRect();
      const hit = document.elementFromPoint(box.left + box.width / 2, box.top + box.height / 2);
      const outlined = style.outlineStyle !== "none" && parseFloat(style.outlineWidth) > 0;
      const reach = outlined ? Math.max(0, parseFloat(style.outlineWidth) + parseFloat(style.outlineOffset)) : 0;
      const rect = el.getBoundingClientRect();
      const ring = { left: rect.left - reach, top: rect.top - reach, right: rect.right + reach, bottom: rect.bottom + reach };
      const describe = (node: Element) => `${node.tagName.toLowerCase()}${node.className && typeof node.className === "string" ? `.${node.className.split(" ")[0]}` : ""}`;
      const clippedBy: string[] = [];
      const maskedBy: string[] = [];
      const { clientWidth, clientHeight } = document.documentElement;
      if (ring.left < -0.5 || ring.top < -0.5 || ring.right > clientWidth + 0.5 || ring.bottom > clientHeight + 0.5) clippedBy.push("the viewport");
      for (let node: Element | null = el; node && node !== document.documentElement; node = node.parentElement) {
        const s = getComputedStyle(node);
        if ((s.maskImage || s.webkitMaskImage || "none") !== "none") maskedBy.push(describe(node));
        if (node === el || node === document.body) continue;
        const [x, y] = [s.overflowX !== "visible", s.overflowY !== "visible"];
        if (!x && !y) continue;
        const outer = node.getBoundingClientRect();
        const left = outer.left + node.clientLeft;
        const top = outer.top + node.clientTop;
        const cut =
          (x && (ring.left < left - 0.5 || ring.right > left + node.clientWidth + 0.5)) || (y && (ring.top < top - 0.5 || ring.bottom > top + node.clientHeight + 0.5));
        if (cut) clippedBy.push(describe(node));
      }
      return {
        name: `${el.tagName.toLowerCase()} "${(el.getAttribute("aria-label") ?? el.textContent ?? "").trim().slice(0, 40)}"`,
        outlined,
        coveredBy: hit && el.contains(hit) ? null : hit ? `${hit.tagName.toLowerCase()} "${(hit.getAttribute("alt") ?? hit.textContent ?? "").trim().slice(0, 40)}"` : "nothing",
        clippedBy,
        maskedBy,
      };
    });
    if (!stop) break;
    // Tab wraps through the browser's own controls.
    if (stop === "browser") continue;
    if (!stop.outlined) problems.push(`${stop.name} shows no outline`);
    if (stop.coveredBy) problems.push(`${stop.name} is covered by ${stop.coveredBy}`);
    for (const by of stop.clippedBy) problems.push(`${stop.name} has its focus ring cut off by ${by}`);
    for (const by of stop.maskedBy) problems.push(`${stop.name} sits under the mask on ${by}`);
  }
  const unreached = await page.evaluate(() =>
    [...window.walk.left].map((el) => `${el.tagName.toLowerCase()} "${(el.textContent ?? "").trim().slice(0, 40)}"`),
  );
  expect(unreached, "the tab order reaches every visible link, button and field").toEqual([]);
  return problems;
}

export function contrast(page: Page, fg: string, bg: string): Promise<number> {
  return page.evaluate(
    ([fg, bg]) => {
      const context = new OffscreenCanvas(1, 1).getContext("2d", { willReadFrequently: true })!;
      const luminance = (color: string) => {
        context.clearRect(0, 0, 1, 1);
        context.fillStyle = "rgb(1 2 3)";
        context.fillStyle = color;
        if (context.fillStyle === "#010203") throw new Error(`the canvas cannot read ${color}`);
        context.fillRect(0, 0, 1, 1);
        const rgb = [...context.getImageData(0, 0, 1, 1).data.slice(0, 3)].map((v) => v / 255);
        return rgb.map((v) => (v <= 0.04045 ? v / 12.92 : ((v + 0.055) / 1.055) ** 2.4)).reduce((sum, v, i) => sum + v * ([0.2126, 0.7152, 0.0722][i] ?? 0), 0);
      };
      const [a, b] = [luminance(fg), luminance(bg)];
      return (Math.max(a, b) + 0.05) / (Math.min(a, b) + 0.05);
    },
    [fg, bg] as const,
  );
}
