export const SEVERITY_BANDS = [
  { slug: "unspecified", label: "Unspecified", from: 0, upTo: 0 },
  { slug: "trace", label: "Trace", from: 1, upTo: 4 },
  { slug: "debug", label: "Debug", from: 5, upTo: 8 },
  { slug: "info", label: "Info", from: 9, upTo: 12 },
  { slug: "warn", label: "Warn", from: 13, upTo: 16 },
  { slug: "error", label: "Error", from: 17, upTo: 20 },
  { slug: "fatal", label: "Fatal", from: 21, upTo: 24 },
] as const;

export type SeverityBand = (typeof SEVERITY_BANDS)[number];

export function severityBand(severity: number): SeverityBand {
  return SEVERITY_BANDS.find((band) => severity <= band.upTo) ?? SEVERITY_BANDS[6];
}

export function severityLabel(severity: number): string {
  return severityBand(severity).label;
}
