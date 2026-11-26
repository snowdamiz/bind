import type { MatchKind, SkeletonPart, Template, TemplateSource, TemplateStatus } from "../api/registry.ts";

export const STATUS: Record<TemplateStatus, { label: string; summary: string }> = {
  dormant: { label: "Dormant", summary: "Bind knows this logging call from your code. It has no spec and no event type yet." },
  provisional: { label: "Provisional", summary: "A provisional spec parses this template until someone reviews it." },
  active: { label: "Active", summary: "An active spec parses this template into typed events." },
  retired: { label: "Retired", summary: "This template is retired. Bind keeps it for history." },
};

export const MATCH_KIND: Record<MatchKind, string> = {
  text: "Text line",
  object: "JSON object",
  args: "Template and arguments",
};

export function sourceLabel(source: TemplateSource): string {
  switch (source.kind) {
    case "callsite":
      return `${source.path}:${source.line}`;
    case "sdk_template":
      return "Captured by the SDK";
    case "mined":
      return "Mined from log lines";
    default: {
      const exhaustive: never = source;
      return exhaustive;
    }
  }
}

export function skeletonText(parts: readonly SkeletonPart[]): string {
  return parts.map((part) => ("lit" in part ? part.lit : `{${part.hole}}`)).join("");
}

export function totalRecords(templates: readonly Template[]): bigint {
  return templates.reduce((sum, t) => sum + (t.activity.kind === "seen" ? t.activity.records : 0n), 0n);
}

// Most records first, then the most recently seen, then templates no line has matched. IDs break ties, so the
// order is the same on every load.
function compare(a: Template, b: Template): number {
  const ra = a.activity.kind === "seen" ? a.activity.records : -1n;
  const rb = b.activity.kind === "seen" ? b.activity.records : -1n;
  if (ra !== rb) return ra > rb ? -1 : 1;
  const la = a.activity.kind === "seen" ? a.activity.lastSeen.getTime() : 0;
  const lb = b.activity.kind === "seen" ? b.activity.lastSeen.getTime() : 0;
  if (la !== lb) return lb - la;
  return a.id < b.id ? -1 : a.id > b.id ? 1 : 0;
}

export function sortTemplates(templates: readonly Template[]): Template[] {
  return [...templates].sort(compare);
}
