import { existsSync } from "node:fs";
import { join } from "node:path";
import { fileURLToPath } from "node:url";
import type { Plugin, UserConfig } from "vite";

const TARGET = "es2023";

const policy = {
  target: TARGET,
  cssTarget: TARGET,
  cssMinify: "lightningcss",
  assetsInlineLimit: 0,
} as const satisfies UserConfig["build"];

const publicDir = fileURLToPath(new URL("./public", import.meta.url));

export function design(): Plugin {
  return {
    name: "dipper:design",
    enforce: "post",
    config: () => ({ publicDir, build: policy }),
    configEnvironment: () => ({ build: policy }),
    configResolved: ({ root }) => {
      const own = join(root, "public");
      if (existsSync(own)) {
        throw new Error(
          `${own} would never be served: design() serves design/public at / for every surface. Move files every surface serves into design/public. A file only one surface serves has no place yet.`,
        );
      }
    },
  };
}
