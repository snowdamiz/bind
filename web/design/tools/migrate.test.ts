import { execFileSync } from "node:child_process";
import { copyFileSync, existsSync, mkdirSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { dirname, join } from "node:path";
import { fileURLToPath } from "node:url";
import { afterEach, expect, test } from "vitest";

const script = fileURLToPath(new URL("./migrate.mjs", import.meta.url));
let repo = "";

afterEach(() => rmSync(repo, { recursive: true, force: true }));

function branchCutBeforeTheMove() {
  repo = mkdtempSync(join(tmpdir(), "design-migrate-"));
  const web = join(repo, "web");
  const files: Record<string, string> = {
    "src/ui/button.tsx": "export function Button() {}\n",
    "src/ui/button.module.css": ".button {\n}\n",
    "src/ui/wizard.tsx": "export function Wizard() {}\n",
    "src/styles/tokens.css": ":root {\n}\n",
    "src/styles/base.css": "body {\n}\n",
    "src/styles/print.css": "@media print {\n}\n",
    "src/main.tsx": 'import "./styles/tokens.css";\nimport "./styles/base.css";\nimport "./styles/print.css";\n',
    "src/pages/login.tsx": 'import { Button } from "../ui/button.tsx";\nimport { Wizard } from "../ui/wizard.tsx";\n',
    "public/brand/logo.svg": "<svg/>\n",
    "public/robots.txt": "User-agent: *\n",
  };
  for (const [path, body] of Object.entries(files)) {
    mkdirSync(dirname(join(web, path)), { recursive: true });
    writeFileSync(join(web, path), body);
  }
  mkdirSync(join(web, "design/tools"), { recursive: true });
  copyFileSync(script, join(web, "design/tools/migrate.mjs"));
  execFileSync("git", ["init", "--quiet", repo]);
  execFileSync("git", ["-C", repo, "add", "--all"]);
  return {
    web,
    run: () => execFileSync("node", [join(web, "design/tools/migrate.mjs")], { encoding: "utf8" }),
    status: () => execFileSync("git", ["-C", repo, "status", "--porcelain"], { encoding: "utf8" }),
    read: (path: string) => readFileSync(join(web, path), "utf8"),
    has: (path: string) => existsSync(join(web, path)),
  };
}

test("the move takes only the files it names, and a file added since stays where it is", () => {
  const tree = branchCutBeforeTheMove();
  tree.run();

  for (const path of ["design/ui/button.tsx", "design/ui/button.module.css", "design/tokens.css", "design/base.css", "design/public/brand/logo.svg"]) {
    expect(tree.has(path), path).toBe(true);
  }
  for (const path of ["src/ui/wizard.tsx", "src/styles/print.css", "public/robots.txt"]) expect(tree.has(path), path).toBe(true);
  for (const path of ["design/ui/wizard.tsx", "design/print.css", "design/public/robots.txt", "src/ui/button.tsx", "public/brand"]) {
    expect(tree.has(path), path).toBe(false);
  }
  expect(tree.read("design/ui/button.module.css")).toBe("@layer components {\n.button {\n}\n}\n");
  expect(tree.read("src/pages/login.tsx")).toBe('import { Button } from "#design";\nimport { Wizard } from "../ui/wizard.tsx";\n');
  expect(tree.read("src/main.tsx")).toBe('import "#design/global.css";\nimport "./styles/print.css";\n');
});

test("a second run changes nothing", () => {
  const tree = branchCutBeforeTheMove();
  tree.run();
  const after = tree.status();
  expect(tree.run()).toBe("");
  expect(tree.status()).toBe(after);
});
