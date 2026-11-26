import { describe, expect, it } from "vitest";
import { severityLabel } from "./severity.ts";

describe("severityLabel", () => {
  it("names the OpenTelemetry severity bands", () => {
    expect([0, 1, 4, 5, 9, 12, 13, 17, 21, 24].map(severityLabel)).toEqual([
      "Unspecified",
      "Trace",
      "Trace",
      "Debug",
      "Info",
      "Info",
      "Warn",
      "Error",
      "Fatal",
      "Fatal",
    ]);
  });
});
