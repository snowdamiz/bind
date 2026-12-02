import { readdirSync, readFileSync } from "node:fs";
import { dirname, join, relative, resolve, sep } from "node:path";
import { fileURLToPath } from "node:url";
import { expect, test } from "vitest";

const web = fileURLToPath(new URL("..", import.meta.url));
const entries = Object.keys((JSON.parse(readFileSync(join(web, "package.json"), "utf8")) as { imports: Record<string, string> }).imports);
const SKIP = new Set(["node_modules", "dist", ".astro", "public", "test-results", "playwright-report"]);

function sources(dir: string): string[] {
  return readdirSync(dir, { withFileTypes: true }).flatMap((entry) => {
    const path = join(dir, entry.name);
    if (entry.isDirectory()) return SKIP.has(entry.name) ? [] : sources(path);
    return /\.(tsx?|astro|css)$/.test(entry.name) ? [path] : [];
  });
}

const files = sources(web);
const specifiers = (file: string) => [...readFileSync(file, "utf8").matchAll(/(?:\bfrom|\bimport|@import)\s*\(?\s*["']([^"']+)["']/g)].map((m) => m[1] ?? "");
const inside = (root: string) => (path: string) => path.startsWith(join(web, root) + sep);
const outside = (root: string) => (path: string) => !inside(root)(path);

const RULES = [
  { from: outside("design"), to: inside("design"), rule: "reaches design/ only through #design" },
  { from: inside("design"), to: outside("design"), rule: "design imports nothing outside itself" },
  { from: inside("site"), to: inside("src"), rule: "the site imports no app code" },
];

test("relative imports respect the design-system boundary", () => {
  const broken = files.flatMap((file) =>
    specifiers(file)
      .filter((spec) => spec.startsWith("."))
      .map((spec) => resolve(dirname(file), spec))
      .flatMap((target) => RULES.filter((r) => r.from(file) && r.to(target)).map((r) => `${relative(web, file)} -> ${relative(web, target)}: ${r.rule}`)),
  );
  expect(broken).toEqual([]);
});

test("every #design specifier is an entry declared in package.json", () => {
  const unlisted = files.flatMap((file) =>
    specifiers(file)
      .filter((spec) => spec.startsWith("#design") && !entries.includes(spec))
      .map((spec) => `${relative(web, file)} imports ${spec}`),
  );
  expect(unlisted).toEqual([]);
});

test(".astro files take only the global stylesheet, so components are used from typechecked .tsx", () => {
  const astro = files.filter((file) => file.endsWith(".astro"));
  const misuse = astro.flatMap((file) =>
    specifiers(file)
      .filter((spec) => spec.startsWith("#design") && spec !== "#design/global.css")
      .map((spec) => `${relative(web, file)} imports ${spec}`),
  );
  expect(astro.length).toBeGreaterThan(0);
  expect(misuse).toEqual([]);
});

test("every component stylesheet sits in the components layer", () => {
  const ui = join(web, "design", "ui");
  const unlayered = readdirSync(ui)
    .filter((name) => name.endsWith(".module.css"))
    .filter((name) => !readFileSync(join(ui, name), "utf8").startsWith("@layer components {\n"));
  expect(unlayered).toEqual([]);
});

// The build lowers light-dark() against :root, so a color-scheme set anywhere else changes
// nothing in production while it looks right in dev.
test("only base.css and tokens.css declare color-scheme", () => {
  const allowed = new Set([join(web, "design", "base.css"), join(web, "design", "tokens.css")]);
  const declared = files
    .filter((file) => /\.(css|tsx|astro)$/.test(file) && !allowed.has(file))
    .filter((file) => /(?<![\w-])color-scheme\s*:/.test(readFileSync(file, "utf8").replace(/\/\*[\s\S]*?\*\//g, "")))
    .map((file) => relative(web, file));
  expect(declared).toEqual([]);
});

test("every width and height query uses half-open range syntax", () => {
  const queries = files
    .filter((file) => file.endsWith(".css"))
    .flatMap((file) =>
      [...readFileSync(file, "utf8").matchAll(/@(?:media|container)\b([^{]*)\{/g)].map((m) => ({ file: relative(web, file), query: (m[1] ?? "").trim() })),
    );
  const mixed = queries.filter(({ query }) => /\b(?:min|max)-(?:width|height)\s*:|\b(?:width|height)\s*(?:<=|>(?!=))/.test(query));
  expect(queries.length).toBeGreaterThan(0);
  expect(mixed.map(({ file, query }) => `${file}: ${query}`)).toEqual([]);
});
