import { writeFile } from "node:fs/promises";
import { expect, test, type Page } from "@playwright/test";
import { isolatedProject } from "./helpers.ts";
import { received, renderedColumn, rows, shown, trackErrors } from "./log-stream.ts";

// A recorded trace captures frames and DOM snapshots in the page, which would be measured as the app's cost.
test.use({ trace: "off" });

const TAIL_RATE = 1000;
const TAIL_SECONDS = 12;
const ROW_CAP = 10_000;
const MAX_RENDERED_ROWS = 80;

type FrameStats = { frames: number; p50: number; p95: number; p99: number; worst: number; worstAtMs: number; over50ms: number; maxRendered: number };

async function startFrames(page: Page): Promise<void> {
  await page.evaluate(() => {
    const w = window as unknown as { __frames: { gaps: number[]; maxRendered: number; stop: boolean } };
    w.__frames = { gaps: [], maxRendered: 0, stop: false };
    let last = performance.now();
    const tick = (now: number) => {
      w.__frames.gaps.push(now - last);
      last = now;
      w.__frames.maxRendered = Math.max(w.__frames.maxRendered, document.querySelectorAll("[role=listitem]").length);
      if (!w.__frames.stop) requestAnimationFrame(tick);
    };
    requestAnimationFrame(tick);
  });
}

async function stopFrames(page: Page): Promise<FrameStats> {
  return page.evaluate(() => {
    const w = window as unknown as { __frames: { gaps: number[]; maxRendered: number; stop: boolean } };
    w.__frames.stop = true;
    const inOrder = w.__frames.gaps.slice(1);
    const worstIndex = inOrder.indexOf(Math.max(...inOrder));
    const worstAtMs = Math.round(inOrder.slice(0, worstIndex).reduce((sum, gap) => sum + gap, 0));
    const gaps = [...inOrder].sort((a, b) => a - b);
    const at = (q: number) => Math.round(gaps[Math.min(gaps.length - 1, Math.floor(q * gaps.length))]! * 10) / 10;
    return {
      frames: gaps.length,
      p50: at(0.5),
      p95: at(0.95),
      p99: at(0.99),
      worst: Math.round(gaps.at(-1)! * 10) / 10,
      worstAtMs,
      over50ms: gaps.filter((gap) => gap > 50).length,
      maxRendered: w.__frames.maxRendered,
    };
  });
}

test("tails 1,000 lines a second with no line dropped, bounded rows and steady frames", async ({ page, request }, info) => {
  test.setTimeout(120_000);
  const { key, logsPath } = await isolatedProject(page, request, "tail");
  const errors = trackErrors(page);
  await page.goto(`${logsPath}?live=1`);
  await expect(page.getByText("Waiting for new lines")).toBeVisible();
  await expect(page.getByText("Live", { exact: true })).toBeVisible();

  await startFrames(page);
  const run = `r${Date.now().toString(36)}`;
  const total = TAIL_RATE * TAIL_SECONDS;
  const response = await request.post("/__fixture/logs/stream", {
    headers: { Authorization: `Bearer ${key}` },
    data: { rate: TAIL_RATE, seconds: TAIL_SECONDS, run },
    timeout: 60_000,
  });
  const result = (await response.json()) as { sent: number; delivered: number[] };
  expect(result).toEqual({ sent: total, delivered: [total] });
  await expect(received(page)).toHaveText(`${total.toLocaleString("en-US")} new lines received`, { timeout: 5000 });
  const frames = await stopFrames(page);

  await expect(shown(page)).toHaveText(`${ROW_CAP.toLocaleString("en-US")} lines, newest first`);
  await expect(rows(page).first()).toHaveAttribute("aria-setsize", String(ROW_CAP));
  const top = await renderedColumn(page, 3);
  const expected = Array.from({ length: top.length }, (_, i) => `tail ${run} line ${String(total - i).padStart(6, "0")} of ${total}`);
  expect(top, "the newest lines sit on top in order").toEqual(expected);
  expect(frames.maxRendered).toBeLessThanOrEqual(MAX_RENDERED_ROWS);

  await writeFile(info.outputPath("tail.json"), JSON.stringify({ browser: info.project.name, rate: TAIL_RATE, seconds: TAIL_SECONDS, ...result, frames }, null, 2));
  info.annotations.push({ type: "tail-frames", description: JSON.stringify(frames) });
  expect(frames.p50, "the median frame lands on the 60 Hz vsync").toBeLessThanOrEqual(17.5);
  expect(frames.p95, "95% of frames land within two vsyncs").toBeLessThanOrEqual(34);
  expect(frames.over50ms, "frames longer than 50 ms").toBeLessThanOrEqual(Math.ceil(frames.frames * 0.02));
  expect(errors).toEqual([]);
});
