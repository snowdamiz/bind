#!/usr/bin/env node
import { execFileSync } from "node:child_process";
import { existsSync, mkdirSync, readdirSync, readFileSync, rmdirSync, writeFileSync } from "node:fs";
import { dirname, join, relative } from "node:path";
import { fileURLToPath } from "node:url";

const web = fileURLToPath(new URL("../..", import.meta.url));
const git = (...args) => execFileSync("git", ["-C", web, ...args], { stdio: "inherit" });

const PRIMITIVES = ["button", "centered-card", "icon", "logo", "notice", "spinner", "text-field"];
const STYLES = ["base", "tokens"];
const BRAND = ["favicon", "icon", "icon-inverse", "logo", "logo-inverse", "logo-stacked", "logo-stacked-inverse"];

const MOVES = [
  ...PRIMITIVES.flatMap((name) => [`${name}.tsx`, `${name}.module.css`].map((file) => [`src/ui/${file}`, `design/ui/${file}`])),
  ...STYLES.map((name) => [`src/styles/${name}.css`, `design/${name}.css`]),
  ...BRAND.map((name) => [`public/brand/${name}.svg`, `design/public/brand/${name}.svg`]),
];

function move(from, to) {
  const src = join(web, from);
  if (!existsSync(src)) return;
  const dst = join(web, to);
  if (!existsSync(dst)) {
    mkdirSync(dirname(dst), { recursive: true });
    git("mv", from, to);
  } else if (readFileSync(src).equals(readFileSync(dst))) {
    git("rm", "--quiet", "--force", from);
  } else {
    throw new Error(`${from} and ${to} both exist and differ. Merge ${from} into ${to}, delete ${from}, and rerun.`);
  }
  console.log(`moved ${from} -> ${to}`);
}

for (const [from, to] of MOVES) move(from, to);
for (const dir of ["src/ui", "src/styles", "public/brand", "public"]) {
  const path = join(web, dir);
  if (existsSync(path) && readdirSync(path).length === 0) rmdirSync(path);
}

// One line above and one below, with no re-indent, so git still records each file as a rename.
const ui = join(web, "design/ui");
for (const name of PRIMITIVES.map((n) => `${n}.module.css`).filter((n) => existsSync(join(ui, n)))) {
  const css = readFileSync(join(ui, name), "utf8");
  if (css.startsWith("@layer components {\n")) continue;
  writeFileSync(join(ui, name), `@layer components {\n${css.endsWith("\n") ? css : `${css}\n`}}\n`);
  console.log(`layered design/ui/${name}`);
}

const primitiveImport = new RegExp(`^import \\{([^}]+)\\} from "(?:\\.\\.?/(?:\\.\\./)*ui/(?:${PRIMITIVES.join("|")})\\.tsx|#design)";\\n`, "gm");
const styleImports = new RegExp(`^(?:import "\\.\\.?/(?:\\.\\./)*styles/(?:${STYLES.join("|")})\\.css";\\n)+`, "m");

function sources(dir) {
  return readdirSync(dir, { withFileTypes: true }).flatMap((entry) => {
    const path = join(dir, entry.name);
    if (entry.isDirectory()) return sources(path);
    return /\.tsx?$/.test(entry.name) ? [path] : [];
  });
}

for (const file of sources(join(web, "src"))) {
  const before = readFileSync(file, "utf8");
  const names = new Set();
  let first = -1;
  let after = before.replace(primitiveImport, (_line, list, offset) => {
    if (first < 0) first = offset;
    for (const name of list.split(",").map((s) => s.trim()).filter(Boolean)) names.add(name);
    return "";
  });
  if (names.size > 0) {
    const sorted = [...names].sort((a, b) => a.localeCompare(b, "en", { sensitivity: "base" }));
    after = `${after.slice(0, first)}import { ${sorted.join(", ")} } from "#design";\n${after.slice(first)}`;
  }
  after = after.replace(styleImports, 'import "#design/global.css";\n');
  if (after !== before) {
    writeFileSync(file, after);
    console.log(`rewrote ${relative(web, file)}`);
  }
}
