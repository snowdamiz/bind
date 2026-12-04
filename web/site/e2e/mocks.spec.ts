import { expect, test, type Locator, type Page } from "@playwright/test";
import { CHAT, ORDER_PAID, SLOWDOWN, USAGE } from "../src/sample.ts";
import { hero, PHONE, settled } from "./helpers.ts";

const flat = (part: Locator) => part.evaluate((el) => (el.textContent ?? "").replace(/\s+/g, " ").trim());

test("the pull request's failing check is the team's own CI job, and that job runs dipper drift", async ({ page }) => {
  await page.goto("/");
  const pr = page.locator("#drift [data-mock]").filter({ hasText: "Files changed" });
  await expect(pr.locator("li")).toHaveText([/^\s*ci \/ drift\s*\$ dipper drift\b/, /^\s*ci \/ build\b/, /^\s*ci \/ test\b/]);
  await expect(pr.getByText(/Check failure.*ci \/ drift/)).toBeVisible();
  await expect(pr.getByText(/^dipper drift: /)).toBeVisible();
});

test("dipper pull writes one spec per template the registry shows sending lines, since a template's first lines publish its spec", async ({ page }) => {
  await page.setViewportSize({ width: 1440, height: 900 });
  await page.goto("/");
  const sending = /(\d+)\s+sending lines/.exec((await page.locator("#source [data-mock]").first().textContent()) ?? "")?.[1];
  const wrote = /wrote (\d+) specs/.exec((await page.locator("#keep pre").filter({ hasText: "dipper pull" }).textContent()) ?? "")?.[1];
  expect(sending, "the registry's count of templates sending lines").toBeDefined();
  expect(wrote).toBe(sending);
});

test("a registry row with no lines yet shows no event type: it is dormant, or its proposed event name is marked staged", async ({ page }) => {
  await page.setViewportSize({ width: 1440, height: 900 });
  await page.goto("/");
  const rows = await page.locator("#source [data-mock] li", { hasText: /src\/\S+:\d+/ }).evaluateAll((items) =>
    items.map((li) => {
      const texts: string[] = [];
      const walker = document.createTreeWalker(li, NodeFilter.SHOW_TEXT);
      for (let node = walker.nextNode(); node; node = walker.nextNode()) if (node.parentElement?.checkVisibility() && node.textContent?.trim()) texts.push(node.textContent.trim());
      return { lines: !texts.includes("no lines yet"), event: texts.find((t) => /^[a-z_]+\.[a-z_]+$/.test(t)) ?? null, staged: texts.includes("staged"), dormant: texts.includes("dormant") };
    }),
  );
  expect(rows.length, "registry rows").toBeGreaterThan(2);
  const quiet = rows.filter((row) => !row.lines);
  expect(quiet.length, "rows with no lines yet").toBeGreaterThan(0);
  for (const row of quiet) {
    if (row.dormant) expect(row, "a dormant row names no event").toMatchObject({ event: null, staged: false });
    else expect(row, "a proposed event name is marked staged").toMatchObject({ event: expect.any(String), staged: true });
  }
  expect(quiet.some((row) => row.dormant) && quiet.some((row) => row.staged), "both states the plan names").toBe(true);
  for (const row of rows.filter((row) => row.lines)) expect(row, "a row with lines shows its event, unmarked").toMatchObject({ event: expect.any(String), staged: false, dormant: false });
});

const CHAT_SIZES = [{ width: 1280, height: 720 }, PHONE, { width: 320, height: 568 }];

for (const { width, height } of CHAT_SIZES) {
  test(`the hero's p95 tile, the chat's chart and answer, and the Slack alert show one p95, at ${width}x${height}`, async ({ page }) => {
    await page.setViewportSize({ width, height });
    await page.goto("/");
    const p95 = /(\d+) ms/.exec(await flat(hero(page).locator("div[data-f=ms]")))?.[1];
    expect(p95).toBeTruthy();
    const chat = page.locator("#chat [data-mock]");
    await expect(chat.getByText(`${p95} ms`, { exact: true }), "the chart's headline").toBeVisible();
    await expect(chat.getByText(new RegExp(`rose from \\d+\\s+ms to ${p95}\\s+ms`)), "the answer").toBeVisible();
    await expect(chat.getByText(new RegExp(`is ${p95}\\s+ms`)), "the alert").toBeVisible();
  });
}

for (const { width, height } of CHAT_SIZES) {
  test(`the chat chart's release line marks the minute the answer names, at the point where p95 jumps, at ${width}x${height}`, async ({ page }) => {
    await page.setViewportSize({ width, height });
    await page.goto("/");
    await expect(page.locator("#chat [data-mock]").getByText(/at \d\d:\d\d, the minute release/), "the answer").toBeVisible();
    const named = /at (\d\d:\d\d), the minute release/.exec(await flat(page.locator("#chat")))?.[1];
    expect(named, "the answer's minute").toBeTruthy();
    const axis = page.locator("#chat svg + p");
    await expect(axis).toHaveCount(1);
    await expect(axis, "the chart's axis").toBeVisible();
    const { mark, points, from, to } = await axis.evaluate((p) => {
      const svg = p.previousElementSibling!;
      const line = [...svg.querySelectorAll("line")].find((l) => l.getAttribute("x1") === l.getAttribute("x2"))!;
      const stroke = [...svg.querySelectorAll("path")].find((path) => !path.getAttribute("d")!.includes("Z"))!;
      const ends = [...p.querySelectorAll("span")].map((s) => s.textContent!);
      return {
        mark: Number(line.getAttribute("x1")),
        points: [...stroke.getAttribute("d")!.matchAll(/[ML]([\d.]+) ([\d.]+)/g)].map((m) => ({ x: Number(m[1]), y: Number(m[2]) })),
        from: ends[0]!,
        to: ends.at(-1)!,
      };
    });
    const minutes = (clock: string) => Number(clock.slice(0, 2)) * 60 + Number(clock.slice(3));
    const [first, last] = [points[0]!, points.at(-1)!];
    const at = minutes(from) + ((mark - first.x) / (last.x - first.x)) * (minutes(to) - minutes(from));
    expect(Math.round(at), `the line's minute on the axis from ${from} to ${to}`).toBe(minutes(named!));
    const rises = points.slice(1).map((point, i) => points[i]!.y - point.y);
    const jump = points[rises.indexOf(Math.max(...rises)) + 1]!;
    expect(Math.abs(mark - jump.x), "the line's distance from the point that ends the biggest rise").toBeLessThan(1);
  });
}

for (const { width, height } of [PHONE, { width: 320, height: 568 }]) {
  test(`the Runtime funnel's one model call writes a spec, and code parses a line the log viewer shows with that spec, at ${width}x${height}`, async ({ page }) => {
    await page.setViewportSize({ width, height });
    await page.goto("/");
    const funnel = page.locator("#runtime [data-mock]").filter({ hasText: "model call", visible: true });
    await expect(funnel).toHaveCount(1);
    const steps = await funnel.locator(":scope > p").evaluateAll((ps) => ps.filter((p) => p.checkVisibility()).map((p) => (p.textContent ?? "").replace(/\s+/g, " ").trim()));
    const call = steps.indexOf("1 model call");
    expect(call, `the model call among ${JSON.stringify(steps)}`).toBeGreaterThan(-1);
    const spec = /^spec (\S+) v\d+$/.exec(steps[call + 1] ?? "")?.[1];
    expect(spec, `the spec the model call writes, after it in ${JSON.stringify(steps)}`).toBeTruthy();
    const text = steps[call + 2] ?? "";
    expect(steps[call + 3], "the caption under the parsed line").toMatch(/\bcode\b.*\bno model call$/i);
    const rows = await page.locator("#runtime [data-mock] p").evaluateAll((ps) =>
      ps
        .filter((p) => /^\d\d:\d\d:\d\d\.\d+$/.test(p.firstElementChild?.textContent ?? ""))
        .map((p) => ({ line: (p.children[2]?.textContent ?? "").replace(/\s+/g, " ").trim(), event: p.lastElementChild!.textContent! })),
    );
    const row = rows.find((r) => r.line === text);
    expect(row, `the log viewer's row for "${text}"`).toBeDefined();
    expect(row!.event, "the event of that row").toBe(spec);
  });
}

for (const { width, height } of [{ width: 1440, height: 900 }, PHONE, { width: 360, height: 640 }, { width: 320, height: 568 }]) {
  test(`the hero's metric tiles set their values on one line wherever tiles share a row, at ${width}x${height}`, async ({ page }) => {
    await page.setViewportSize({ width, height });
    await page.goto("/");
    await settled(page);
    const tiles = await hero(page)
      .locator("div[data-f]")
      .evaluateAll((els) =>
        els.map((tile) => {
          const value = [...tile.querySelectorAll("p")].find((p) => /^\$?[\d,]+( ms)?$/.test(p.textContent!.trim()))!;
          return { name: tile.querySelector("p")!.textContent!, top: tile.getBoundingClientRect().top, base: value.getBoundingClientRect().bottom };
        }),
      );
    expect(tiles).toHaveLength(3);
    const rows = [...new Set(tiles.map((t) => Math.round(t.top)))].map((top) => tiles.filter((t) => Math.round(t.top) === top));
    expect(rows.some((row) => row.length > 1), "some tiles share a row").toBe(true);
    for (const [first, ...rest] of rows) {
      for (const tile of rest) expect(Math.abs(tile.base - first!.base), `${tile.name}'s value against ${first!.name}'s`).toBeLessThan(1);
    }
  });
}

for (const { width, height } of [{ width: 1440, height: 900 }, PHONE, { width: 320, height: 568 }]) {
  test(`the chat chart's head keeps its value apart from its label, at ${width}x${height}`, async ({ page }) => {
    await page.setViewportSize({ width, height });
    await page.goto("/");
    const head = page.locator("#chat p").filter({ has: page.locator("b") }).filter({ hasText: /\d+ ms$/ });
    const label = head.locator("span").first();
    const value = head.locator("b");
    if (width >= 768) {
      await expect(label, "the chart's label").toBeVisible();
      const [labelBox, valueBox] = await Promise.all([label.boundingBox(), value.boundingBox()]);
      const sameLine = labelBox!.y + labelBox!.height > valueBox!.y;
      if (sameLine) expect(valueBox!.x - (labelBox!.x + labelBox!.width), "space between the label and the value").toBeGreaterThanOrEqual(8);
      return;
    }
    // A phone drops the label and sets the value under the answer, which names the label's query and event.
    await expect(label, "the chart's label").toBeHidden();
    const [query, event] = (await label.textContent())!.split(", ");
    const answer = page.locator("#chat [data-mock]").getByText(`${query} for ${event} rose from`);
    await expect(answer).toBeVisible();
    const rows = await value.evaluate((b) => {
      const range = document.createRange();
      range.selectNodeContents(b);
      return new Set([...range.getClientRects()].map((r) => Math.round(r.top))).size;
    });
    expect(rows, `rows "${await value.textContent()}" sets on`).toBe(1);
    const [valueBox, answerBox, chartBox] = await Promise.all([value.boundingBox(), answer.boundingBox(), page.locator("#chat svg:has(+ p)").boundingBox()]);
    const apart = (a: typeof valueBox, b: typeof valueBox) => a!.x + a!.width <= b!.x || b!.x + b!.width <= a!.x || a!.y + a!.height <= b!.y || b!.y + b!.height <= a!.y;
    expect(apart(valueBox, answerBox), "the value clear of the answer").toBe(true);
    expect(apart(valueBox, chartBox), "the value clear of the chart").toBe(true);
  });
}

test("every section after the hero shows a picture on a phone", async ({ page }) => {
  await page.setViewportSize(PHONE);
  await page.goto("/");
  await settled(page);
  const sections = await page.locator("main > section").all();
  expect(sections.length).toBeGreaterThan(1);
  for (const section of sections.slice(1)) {
    const name = (await section.getAttribute("id")) ?? (await section.getAttribute("aria-labelledby"));
    await expect(section.locator("[data-mock]").filter({ visible: true }).first(), `a picture in ${name}`).toBeVisible();
  }
});

// The pictures each section draws for one layout only, by their data-mock names. The hero's strands are
// drawn for each layout too, and strands.spec.ts checks them.
const LAYOUT_ONLY = {
  phone: { source: ["poster"], runtime: ["funnel"], agent: ["built"], drift: ["breaks"], keep: ["pulled"] },
  wide: { source: ["registry", "renamed"], runtime: ["logs", "fan-in", "wake"], agent: ["changelog"], drift: ["pull-request", "inbox"], keep: ["files", "pull"] },
};

for (const { width, height } of [{ width: 320, height: 568 }, PHONE, { width: 767, height: 1024 }, { width: 768, height: 1024 }, { width: 1440, height: 900 }]) {
  const [shown, hidden] = width < 768 ? ["phone", "wide"] : ["wide", "phone"];
  test(`each section's ${shown}-only pictures show and its ${hidden}-only ones are not drawn, at ${width}x${height}`, async ({ page }) => {
    await page.setViewportSize({ width, height });
    await page.goto("/");
    await settled(page);
    const pictures = await page.locator("main").evaluate(
      (main, layouts) =>
        Object.entries(layouts).flatMap(([layout, sections]) =>
          Object.entries(sections).flatMap(([section, names]) =>
            names.map((name) => {
              const found = [...main.querySelectorAll(`#${section} [data-mock="${name}"]`)];
              const box = found[0]?.getBoundingClientRect();
              return {
                layout,
                name: `${name} in #${section}`,
                count: found.length,
                shown: !!found[0]?.checkVisibility({ opacityProperty: true, visibilityProperty: true }) && box!.width > 0 && box!.height > 0,
                drawn: !!found[0]?.checkVisibility(),
              };
            }),
          ),
        ),
      LAYOUT_ONLY,
    );
    expect(pictures.filter((p) => p.count !== 1).map((p) => `${p.name}: ${p.count} found`), "pictures found once each").toEqual([]);
    expect(pictures.filter((p) => p.layout === shown && !p.shown).map((p) => p.name), `${shown}-only pictures not shown`).toEqual([]);
    expect(pictures.filter((p) => p.layout === hidden && p.drawn).map((p) => p.name), `${hidden}-only pictures drawn`).toEqual([]);
  });
}

test("no mock shows a count over a target as a fraction", async ({ page }) => {
  await page.goto("/");
  const fractions = await page.locator("main [data-mock]").evaluateAll((els) => els.flatMap((el) => el.textContent?.match(/\d[\d,]*\s*\/\s*\d[\d,]*/g) ?? []));
  expect(fractions).toEqual([]);
});

test("the usage picture is one bar per day so far this month, without a fill against a maximum", async ({ page }) => {
  await page.goto("/");
  const price = page.locator("#pricing [data-mock]").filter({ hasText: "GB ingested" });
  await expect(price.locator("svg rect")).toHaveCount(USAGE.gbPerDay.length);
  await expect(price).toContainText(`${Math.round(USAGE.gbPerDay.reduce((a, b) => a + b, 0))} GB`);
});

test("sum(cents) is only shown in dollars when divided by 100", async ({ page }) => {
  await page.goto("/");
  const text = await page.locator("main").evaluate((el) => el.textContent ?? "");
  expect(text.match(/sum\(cents\)(?!\s*\/\s*100)/g) ?? []).toEqual([]);
});

for (const { width, height } of [{ width: 1440, height: 900 }, PHONE]) {
  test(`no word is printed twice in a row, such as a field name after its own value, at ${width}x${height}`, async ({ page }) => {
    await page.setViewportSize({ width, height });
    await page.goto("/");
    const text = await page.locator("main").evaluate((el) => (el as HTMLElement).innerText);
    expect(text.match(/\b([a-z_]+)[ \t]+\1\b/gi) ?? []).toEqual([]);
  });
}

for (const { width, height } of [{ width: 1440, height: 900 }, PHONE]) {
  test(`nothing in a mock crowds the top of a chart's bars, at ${width}x${height}`, async ({ page }) => {
    await page.setViewportSize({ width, height });
    await page.goto("/");
    await settled(page);
    const covered: string[] = [];
    for (const chart of await page.locator("[data-chart]").all()) {
      await chart.scrollIntoViewIfNeeded();
      covered.push(
        ...(await chart.evaluate((svg) =>
          [...svg.querySelectorAll("rect")].flatMap((rect, i) => {
            const r = rect.getBoundingClientRect();
            // 6px above a bar there is only the chart or the box it sits in.
            const hit = document.elementFromPoint(r.left + r.width / 2, r.top - 6);
            return hit && !svg.contains(hit) && !hit.contains(svg) ? [`${svg.getAttribute("data-chart")} bar ${i} under <${hit.tagName.toLowerCase()}> "${hit.textContent?.trim().slice(0, 30)}"`] : [];
          }),
        )),
      );
    }
    expect(covered).toEqual([]);
  });
}

type Box = { x: number; y: number; width: number; height: number };

// The share of a box's pixels that differ from the page's ground, read from a screenshot; the share of
// those the given system colours do not explain; and the share of the box's rows that its most painted
// column paints. A stroke in one of the colours covers some of its pixels fully, and those show the
// colour itself; its antialiased edges blend the colour with the ground. So a painted pixel is explained
// when it is such a blend and the painted region it belongs to holds the colour itself somewhere, looking
// a few pixels past the box for a region it cuts. With a ring, only the band that many pixels wide just
// outside the box counts, where an outline paints.
async function painted(page: Page, box: Box, colours: readonly string[] = [], ring = 0) {
  const view = page.viewportSize()!;
  const reach = ring + 8;
  const [left, top] = [Math.max(0, Math.floor(box.x - reach)), Math.max(0, Math.floor(box.y - reach))];
  const clip = { x: left, y: top, width: Math.min(view.width, Math.ceil(box.x + box.width + reach)) - left, height: Math.min(view.height, Math.ceil(box.y + box.height + reach)) - top };
  const inner = { left: Math.round(box.x - left), top: Math.round(box.y - top), right: Math.round(box.x + box.width - left), bottom: Math.round(box.y + box.height - top) };
  const png = await page.screenshot({ animations: "disabled", clip });
  return page.evaluate(
    async ([src, colours, ring, inner]) => {
      const probe = document.createElement("canvas").getContext("2d", { willReadFrequently: true })!;
      const rgb = (color: string) => {
        probe.fillStyle = color;
        probe.fillRect(0, 0, 1, 1);
        return [...probe.getImageData(0, 0, 1, 1).data.slice(0, 3)];
      };
      const ground = rgb(getComputedStyle(document.body).backgroundColor);
      const sample = document.body.appendChild(document.createElement("span"));
      sample.style.forcedColorAdjust = "none";
      const system = colours.map((name) => {
        sample.style.color = name;
        return rgb(getComputedStyle(sample).color).map((v, k) => v - ground[k]!);
      });
      sample.remove();
      const exact = (pixel: number[]) => system.some((s) => Math.hypot(...pixel.map((v, k) => v - s[k]!)) <= 24);
      const blended = (pixel: number[]) =>
        system.some((s) => {
          const length = s.reduce((sum, v) => sum + v * v, 0);
          const t = length ? Math.min(1, Math.max(0, s.reduce((sum, v, k) => sum + v * pixel[k]!, 0) / length)) : 0;
          return Math.hypot(...pixel.map((v, k) => v - t * s[k]!)) <= 24;
        });
      const img = new Image();
      img.src = src;
      await img.decode();
      const canvas = document.createElement("canvas");
      const [width, height] = [img.width, img.height];
      [canvas.width, canvas.height] = [width, height];
      const context = canvas.getContext("2d")!;
      context.drawImage(img, 0, 0);
      const { data } = context.getImageData(0, 0, width, height);
      const delta = (i: number) => [0, 1, 2].map((k) => data[i * 4 + k]! - ground[k]!);
      const paint = Array.from({ length: width * height }, (_, i) => delta(i).reduce((sum, v) => sum + Math.abs(v), 0) > 96);
      const region = new Array<number>(width * height).fill(-1);
      const full: boolean[] = [];
      for (let i = 0; i < paint.length; i++) {
        if (!paint[i] || region[i]! >= 0) continue;
        const id = full.length;
        full.push(false);
        region[i] = id;
        for (const stack = [i]; stack.length; ) {
          const j = stack.pop()!;
          full[id] ||= exact(delta(j));
          const [x, y] = [j % width, Math.floor(j / width)];
          for (const [dx, dy] of [[-1, -1], [0, -1], [1, -1], [-1, 0], [1, 0], [-1, 1], [0, 1], [1, 1]] as const) {
            const k = (y + dy) * width + x + dx;
            if (x + dx < 0 || x + dx >= width || y + dy < 0 || y + dy >= height || !paint[k] || region[k]! >= 0) continue;
            region[k] = id;
            stack.push(k);
          }
        }
      }
      const within = (x: number, y: number, by: number) => x >= inner.left - by && x < inner.right + by && y >= inner.top - by && y < inner.bottom + by;
      const columns = new Array<number>(width).fill(0);
      let [counted, differ, foreign] = [0, 0, 0];
      for (let i = 0; i < paint.length; i++) {
        const [x, y] = [i % width, Math.floor(i / width)];
        if (!within(x, y, ring) || (ring && within(x, y, 0))) continue;
        counted++;
        if (!paint[i]) continue;
        differ++;
        columns[x]!++;
        if (!full[region[i]!] || !blended(delta(i))) foreign++;
      }
      return { share: differ / counted, foreign: differ ? foreign / differ : 0, column: Math.max(...columns) / (inner.bottom - inner.top + 2 * ring) };
    },
    [`data:image/png;base64,${png.toString("base64")}`, colours, ring, inner] as const,
  );
}

test.describe("forced colors", () => {
  test.skip(({ browserName }) => browserName !== "chromium", "Only Chromium emulates forced colors.");
  test.use({ viewport: PHONE, reducedMotion: "reduce" });

  for (const colorScheme of ["light", "dark"] as const) {
    test(`the bars of Stored lines, First dashboard and the usage picture still paint, in ${colorScheme}`, async ({ page }) => {
      await page.emulateMedia({ forcedColors: "active", colorScheme });
      await page.goto("/");
      await settled(page);
      const charts = page.locator("[data-chart]");
      await expect(charts).toHaveCount(4);
      for (const chart of await charts.all()) {
        await chart.scrollIntoViewIfNeeded();
        expect((await painted(page, (await chart.boundingBox())!)).share, `the ${await chart.getAttribute("data-chart")} bars' share of painted pixels`).toBeGreaterThan(0.1);
      }
    });

    test(`the phone diagrams' stems, Source's legend swatches and Runtime's pills still paint, in ${colorScheme}`, async ({ page }) => {
      await page.emulateMedia({ forcedColors: "active", colorScheme });
      await page.goto("/");
      await settled(page);
      const funnel = page.locator("#runtime [data-mock]").filter({ hasText: "model call", visible: true });
      const stems = funnel.locator(":scope > span");
      await expect(stems.first()).toBeVisible();
      for (const stem of await stems.all()) {
        await stem.scrollIntoViewIfNeeded();
        expect((await painted(page, (await stem.boundingBox())!)).share, "a stem's share of painted pixels").toBeGreaterThan(0.5);
      }
      const legend = page.locator("#source [data-mock] p").filter({ hasText: /have sent none yet/, visible: true });
      await legend.scrollIntoViewIfNeeded();
      // Each entry's swatch: the strip of the entry before its text starts.
      const swatches = await legend.locator(":scope > span").evaluateAll((spans) =>
        spans.map((span) => {
          const box = span.getBoundingClientRect();
          const range = document.createRange();
          range.selectNodeContents(span);
          const text = [...range.getClientRects()].find((r) => r.width > 1 && r.left > box.left)!;
          return { x: box.left, y: box.top, width: text.left - box.left, height: box.height };
        }),
      );
      expect(swatches).toHaveLength(2);
      for (const swatch of swatches) expect((await painted(page, swatch)).share, "a legend swatch's share of painted pixels").toBeGreaterThan(0.1);
      const pills = funnel.locator(":scope > p").filter({ hasText: /^\s*(1 shape|1 model call|spec \S+ v\d+)$/ });
      await expect(pills).toHaveCount(3);
      for (const pill of await pills.all()) {
        await pill.scrollIntoViewIfNeeded();
        expect((await painted(page, (await pill.boundingBox())!, [], 2)).share, `the outline of "${await pill.textContent()}", as a share of the ring around it`).toBeGreaterThan(0.2);
      }
    });

    test(`the phone's pills, chips and chat bubble keep their edge in CanvasText, in ${colorScheme}`, async ({ page }) => {
      await page.emulateMedia({ forcedColors: "active", colorScheme });
      await page.goto("/");
      await settled(page);
      const closing = page.locator('section[aria-labelledby="closing-title"]');
      for (const edged of [
        hero(page).getByText("Read-only", { exact: true }),
        hero(page).getByText("event", { exact: true }),
        page.locator("#runtime [data-mock]").getByText("reparsed by code", { exact: true }),
        page.locator("#drift [data-mock]").getByText("breaking", { exact: true }),
        page.locator("#chat [data-mock]").getByText(CHAT.question, { exact: true }),
        page.locator("#chat [data-mock]").getByText(SLOWDOWN.release, { exact: true }),
        closing.getByText("Read-only", { exact: true }),
        closing.getByText(ORDER_PAID.event, { exact: true }),
      ]) {
        const shown = edged.filter({ visible: true });
        await expect(shown).toHaveCount(1);
        await shown.scrollIntoViewIfNeeded();
        const name = (await shown.textContent())!.trim();
        const { share, foreign } = await painted(page, (await shown.boundingBox())!, ["CanvasText"], 2);
        expect.soft(share, `the outline of "${name}", as a share of the ring around it`).toBeGreaterThan(0.2);
        expect.soft(foreign, `the outline of "${name}", as a share of its painted pixels off CanvasText`).toBeLessThan(0.05);
      }
    });

    test(`the closing timeline's connectors run from mark to mark and they and the live dot paint in CanvasText, in ${colorScheme}`, async ({ page }) => {
      await page.emulateMedia({ forcedColors: "active", colorScheme });
      await page.goto("/");
      await settled(page);
      const steps = page.locator('section[aria-labelledby="closing-title"] ol > li');
      await expect(steps).toHaveCount(3);
      await steps.first().scrollIntoViewIfNeeded();
      // Each step's mark leads its head; a connector runs down from one mark to the next.
      const marks = await steps.locator(":scope > p:first-child > :first-child").evaluateAll((els) => els.map((el) => el.getBoundingClientRect().toJSON() as DOMRect));
      expect(marks).toHaveLength(3);
      for (const [i, mark] of marks.slice(0, -1).entries()) {
        const next = marks[i + 1]!;
        const left = Math.min(mark.left, next.left);
        const gap = { x: left, y: mark.bottom + 1, width: Math.max(mark.right, next.right) - left, height: next.top - mark.bottom - 2 };
        const { column, foreign } = await painted(page, gap, ["CanvasText"]);
        expect(column, `the connector under step ${i + 1}'s mark, as a share of the rows down to the next mark`).toBeGreaterThanOrEqual(0.85);
        expect(foreign, `the connector under step ${i + 1}'s mark, as a share of its painted pixels off CanvasText`).toBeLessThan(0.05);
      }
      const dot = marks.at(-1)!;
      const { share, foreign } = await painted(page, { x: dot.left, y: dot.top, width: dot.width, height: dot.height }, ["CanvasText"]);
      expect(share, "the live dot's share of painted pixels").toBeGreaterThan(0.5);
      expect(foreign, "the live dot's painted pixels off CanvasText").toBeLessThan(0.05);
    });
  }
});
