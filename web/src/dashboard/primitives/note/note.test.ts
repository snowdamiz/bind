import { describe, expect, it } from "vitest";
import { noteParts } from "./note";

describe("note text", () => {
  it("keeps only declared scalar references and hides literal numeric text", () => {
    expect(noteParts({
      text: "123 orders: {{orders}} / {{unknown}}. [Runbook ٢](https://example.com/2)",
      bindings: [{ name: "orders" }],
    })).toEqual([
      { kind: "text", text: "— orders: " },
      { kind: "binding", name: "orders" },
      { kind: "text", text: " / " },
      { kind: "text", text: "—" },
      { kind: "text", text: ". " },
      { kind: "link", text: "Runbook —", href: "https://example.com/2" },
    ]);
  });

  it.each(["javascript:alert", "data:text/html,<svg>", "//example.com", "/\\example.com", "https://user@example.com", "https://example.com/a b"])(
    "renders disallowed link %s as text",
    href => expect(noteParts({ text: `[Guide](${href})` })).toEqual([{ kind: "text", text: "Guide" }]),
  );

  it("supports local paths and leaves markup as plain text", () => {
    expect(noteParts({ text: "<b>Note</b> [Guide](/guide)" })).toEqual([
      { kind: "text", text: "<b>Note</b> " },
      { kind: "link", text: "Guide", href: "/guide" },
    ]);
  });
});
