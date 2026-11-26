import { describe, expect, it } from "vitest";
import { ago } from "./when.ts";

const rtf = new Intl.RelativeTimeFormat(undefined, { numeric: "always" });
const now = new Date("2026-11-26T12:00:00Z");
const before = (seconds: number) => new Date(now.getTime() - seconds * 1000);

describe("ago", () => {
  it("names the largest whole unit that has passed", () => {
    expect(ago(before(44), now)).toBe("just now");
    expect(ago(before(50), now)).toBe(rtf.format(-1, "minute"));
    expect(ago(before(59 * 60 + 59), now)).toBe(rtf.format(-59, "minute"));
    expect(ago(before(3 * 3600 + 120), now)).toBe(rtf.format(-3, "hour"));
    expect(ago(before(6 * 86_400 + 3600), now)).toBe(rtf.format(-6, "day"));
    expect(ago(before(15 * 86_400), now)).toBe(rtf.format(-2, "week"));
    expect(ago(before(61 * 86_400), now)).toBe(rtf.format(-2, "month"));
    expect(ago(before(800 * 86_400), now)).toBe(rtf.format(-2, "year"));
  });

  it("reads a time ahead of now as just now", () => {
    expect(ago(new Date(now.getTime() + 90_000), now)).toBe("just now");
  });
});
