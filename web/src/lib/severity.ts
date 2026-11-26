const BANDS = [
  { upTo: 0, label: "Unspecified" },
  { upTo: 4, label: "Trace" },
  { upTo: 8, label: "Debug" },
  { upTo: 12, label: "Info" },
  { upTo: 16, label: "Warn" },
  { upTo: 20, label: "Error" },
  { upTo: 24, label: "Fatal" },
] as const;

export function severityLabel(severity: number): string {
  return BANDS.find((band) => severity <= band.upTo)?.label ?? "Fatal";
}
