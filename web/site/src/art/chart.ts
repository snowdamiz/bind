export type Box = { w: number; h: number; pad?: number };

// The x of the point at index i in a line of count points across the box.
export function pointX(i: number, count: number, box: Box): number {
  const pad = box.pad ?? 4;
  return pad + (i * (box.w - 2 * pad)) / Math.max(1, count - 1);
}

function scale(values: readonly number[], box: Box, floor = 0) {
  const pad = box.pad ?? 4;
  const lo = Math.min(floor, ...values);
  const hi = Math.max(...values);
  return values.map((v, i) => [pointX(i, values.length, box), box.h - pad - ((v - lo) / (hi - lo || 1)) * (box.h - 2 * pad)] as const);
}

const round = (n: number) => Math.round(n * 10) / 10;

export function linePath(values: readonly number[], box: Box, floor?: number): string {
  return scale(values, box, floor)
    .map(([x, y], i) => `${i ? "L" : "M"}${round(x)} ${round(y)}`)
    .join(" ");
}

export function areaPath(values: readonly number[], box: Box, floor?: number): string {
  const points = scale(values, box, floor);
  const first = points[0];
  const last = points[points.length - 1];
  if (!first || !last) return "";
  return `${linePath(values, box, floor)} L${round(last[0])} ${box.h} L${round(first[0])} ${box.h} Z`;
}

export function bars(values: readonly number[], box: Box, gap = 3): { x: number; y: number; w: number; h: number }[] {
  const hi = Math.max(...values);
  const w = (box.w - gap * (values.length - 1)) / values.length;
  return values.map((v, i) => {
    const h = Math.max(2, (v / hi) * box.h);
    return { x: round(i * (w + gap)), y: round(box.h - h), w: round(w), h: round(h) };
  });
}
