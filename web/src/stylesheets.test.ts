import { readdirSync, readFileSync } from "node:fs";
import { dirname, relative, resolve } from "node:path";
import { fileURLToPath } from "node:url";
import { expect, test } from "vitest";

const src = fileURLToPath(new URL(".", import.meta.url));
const files = readdirSync(src, { recursive: true, encoding: "utf8" })
  .filter((file) => /\.(tsx?|css)$/.test(file))
  .map((file) => resolve(src, file));

test("a component's stylesheet is imported by that component alone", () => {
  const borrowed = files.flatMap((file) =>
    [...readFileSync(file, "utf8").matchAll(/\bfrom\s+["'](\.[^"']+\.module\.css)["']/g)]
      .map((match) => resolve(dirname(file), match[1] ?? ""))
      .filter((sheet) => {
        const owner = sheet.replace(/\.module\.css$/, ".tsx");
        return files.includes(owner) && owner !== file;
      })
      .map((sheet) => `${relative(src, file)} imports ${relative(src, sheet)}`),
  );
  expect(borrowed).toEqual([]);
});
