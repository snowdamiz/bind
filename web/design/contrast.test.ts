import { readFileSync } from "node:fs";
import { expect, test } from "vitest";

const css = readFileSync(new URL("./tokens.css", import.meta.url), "utf8");
const pairs = new Map(
  [...css.matchAll(/--color-([\w-]+):\s*light-dark\((oklch\([^)]*\)),\s*(oklch\([^)]*\))\)/g)].map((m) => [m[1] ?? "", [m[2] ?? "", m[3] ?? ""] as const]),
);

type Rgb = [number, number, number];

function srgb(oklch: string): { rgb: Rgb; alpha: number } {
  const m = /oklch\(([\d.]+)%\s+([\d.]+)\s+([\d.]+)(?:\s*\/\s*([\d.]+)%)?\)/.exec(oklch);
  if (!m) throw new Error(`cannot parse ${oklch}`);
  const [L, C, H] = [Number(m[1]) / 100, Number(m[2]), (Number(m[3]) * Math.PI) / 180];
  const [a, b] = [C * Math.cos(H), C * Math.sin(H)];
  const l = (L + 0.3963377774 * a + 0.2158037573 * b) ** 3;
  const mm = (L - 0.1055613458 * a - 0.0638541728 * b) ** 3;
  const s = (L - 0.0894841775 * a - 1.291485548 * b) ** 3;
  const linear = [
    4.0767416621 * l - 3.3077115913 * mm + 0.2309699292 * s,
    -1.2684380046 * l + 2.6097574011 * mm - 0.3413193965 * s,
    -0.0041960863 * l - 0.7034186147 * mm + 1.707614701 * s,
  ];
  const rgb = linear.map((v) => {
    const c = Math.min(1, Math.max(0, v));
    return c <= 0.0031308 ? 12.92 * c : 1.055 * c ** (1 / 2.4) - 0.055;
  }) as Rgb;
  return { rgb, alpha: m[4] === undefined ? 1 : Number(m[4]) / 100 };
}

function color(name: string, scheme: 0 | 1, ground?: Rgb): Rgb {
  const pair = pairs.get(name);
  if (!pair) throw new Error(`--color-${name} is not a light-dark() pair`);
  const { rgb, alpha } = srgb(pair[scheme]);
  if (alpha === 1) return rgb;
  const under = ground ?? color("bg", scheme);
  return rgb.map((v, i) => v * alpha + (under[i] ?? 0) * (1 - alpha)) as Rgb;
}

const luminance = (rgb: Rgb) =>
  rgb.map((v) => (v <= 0.04045 ? v / 12.92 : ((v + 0.055) / 1.055) ** 2.4)).reduce((sum, v, i) => sum + v * ([0.2126, 0.7152, 0.0722][i] ?? 0), 0);

function ratio(fg: string, bg: string, scheme: 0 | 1): number {
  const ground = color(bg, scheme);
  const [a, b] = [luminance(color(fg, scheme, ground)), luminance(ground)];
  return (Math.max(a, b) + 0.05) / (Math.min(a, b) + 0.05);
}

const TEXT_ON: Record<string, string[]> = {
  text: ["bg", "surface", "surface-sunken", "surface-hover", "surface-selected", "panel", "panel-inset", "row-hover", "row-current", "control", "control-hover", "well", "well-focus", "danger-surface", "info-surface", "accent-surface", "code-bg", "code-added", "code-removed"],
  "text-muted": ["bg", "surface", "surface-sunken", "surface-hover", "surface-selected", "panel", "panel-inset", "row-hover", "row-current", "control", "well", "info-surface", "accent-surface", "code-bg", "code-added", "code-removed"],
  "text-faint": ["bg", "surface", "surface-sunken", "surface-hover", "surface-selected", "panel", "panel-inset", "row-hover", "row-current", "control", "control-hover", "well", "well-focus", "accent-surface", "code-bg"],
  "accent-text": ["bg", "surface", "surface-hover", "accent-surface"],
  "code-string": ["surface", "code-bg"],
  "on-primary": ["primary", "primary-hover"],
  "on-accent": ["accent", "accent-hover"],
  danger: ["bg", "surface", "surface-sunken", "well"],
  "danger-text": ["danger-surface"],
  "inverse-text": ["inverse-bg"],
  "inverse-muted": ["inverse-bg"],
};

test("every text color meets WCAG AA on the grounds it is set on, in both schemes", () => {
  const failures = Object.entries(TEXT_ON).flatMap(([fg, grounds]) =>
    grounds.flatMap((bg) =>
      ([0, 1] as const)
        .map((scheme) => ({ scheme, r: ratio(fg, bg, scheme) }))
        .filter(({ r }) => r < 4.5)
        .map(({ scheme, r }) => `${scheme ? "dark" : "light"}: --color-${fg} on --color-${bg} is ${r.toFixed(2)}:1`),
    ),
  );
  expect(failures).toEqual([]);
});

const EDGE_ON: Record<string, string[]> = {
  focus: ["bg", "surface", "surface-sunken", "panel", "header-bg", "well", "control"],
  text: ["surface-sunken", "row-hover", "row-current", "surface", "surface-hover", "surface-selected"],
  "inverse-text": ["inverse-bg"],
  danger: ["surface", "well"],
  primary: ["bg", "surface", "panel"],
  accent: ["bg", "surface", "inverse-bg"],
};

test("every focus ring, error ring, filled button and current-item mark keeps 3:1 against the ground around it, in both schemes", () => {
  const failures = Object.entries(EDGE_ON).flatMap(([edge, grounds]) =>
    grounds.flatMap((bg) =>
      ([0, 1] as const)
        .map((scheme) => ({ scheme, r: ratio(edge, bg, scheme) }))
        .filter(({ r }) => r < 3)
        .map(({ scheme, r }) => `${scheme ? "dark" : "light"}: --color-${edge} against --color-${bg} is ${r.toFixed(2)}:1`),
    ),
  );
  expect(failures).toEqual([]);
});

test("wells sink below the card and controls do not, in both schemes", () => {
  const failures = ([0, 1] as const).flatMap((scheme) => {
    const [well, card, control] = ["well", "surface", "control"].map((name) => luminance(color(name, scheme)));
    const label = scheme ? "dark" : "light";
    return [
      ...(well! < card! ? [] : [`${label}: --color-well is not darker than --color-surface`]),
      ...(control! >= card! ? [] : [`${label}: --color-control is darker than --color-surface`]),
    ];
  });
  expect(failures).toEqual([]);
});
