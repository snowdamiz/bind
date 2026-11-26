import { expect, type Page } from "@playwright/test";

export const list = (page: Page) => page.getByRole("list", { name: "Log lines" });
export const rows = (page: Page) => list(page).getByRole("listitem");
export const shown = (page: Page) => page.getByText(/^[\d,]+ lines?, newest first$/);
export const received = (page: Page) => page.getByText(/^[\d,]+ new lines received$/);

export const number = (text: string | null) => Number((text ?? "").replace(/[^\d]/g, ""));

export function trackErrors(page: Page): string[] {
  const errors: string[] = [];
  page.on("pageerror", (error) => errors.push(String(error)));
  page.on("console", (message) => {
    if (message.type() === "error" && !message.text().includes("status of 401")) errors.push(message.text());
  });
  return errors;
}

export async function renderedColumn(page: Page, column: number): Promise<string[]> {
  return rows(page).locator("button").evaluateAll((buttons, i) => buttons.map((b) => b.children[i]?.textContent ?? ""), column);
}

export async function pageToEnd(page: Page): Promise<void> {
  const end = page.getByText("No older lines in this range.");
  await expect(async () => {
    await list(page).evaluate((el) => {
      const scroller = el.parentElement!;
      scroller.scrollTop = scroller.scrollHeight;
    });
    await expect(end).toBeVisible({ timeout: 500 });
  }).toPass({ timeout: 60_000, intervals: [50] });
}

export async function keysInListOrder(page: Page): Promise<string[]> {
  return list(page).evaluate(async (el) => {
    const scroller = el.parentElement!;
    const keys = new Map<number, string>();
    const frames = () => new Promise((resolve) => requestAnimationFrame(() => requestAnimationFrame(resolve)));
    scroller.scrollTop = 0;
    await frames();
    for (;;) {
      for (const item of el.querySelectorAll("[role=listitem]")) {
        keys.set(Number(item.getAttribute("aria-posinset")), item.querySelector("button")!.dataset.key!);
      }
      if (scroller.scrollTop + scroller.clientHeight >= scroller.scrollHeight - 1) break;
      scroller.scrollTop += scroller.clientHeight;
      await frames();
    }
    return [...keys.entries()].sort((a, b) => a[0] - b[0]).map(([, key]) => key);
  });
}

export function expectNewestFirst(keys: string[]): void {
  const parsed = keys.map((key) => key.split("-").map(BigInt) as [bigint, bigint]);
  const outOfOrder = parsed.findIndex(([ts, seq], i) => {
    if (i === 0) return false;
    const [prevTs, prevSeq] = parsed[i - 1]!;
    return !(prevTs > ts || (prevTs === ts && prevSeq > seq));
  });
  expect(outOfOrder, "every line is older than the one above it, with no line twice").toBe(-1);
  expect(new Set(keys).size).toBe(keys.length);
}
