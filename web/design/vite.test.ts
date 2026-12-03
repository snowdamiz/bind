import { mkdirSync, mkdtempSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { resolveConfig } from "vite";
import { expect, test } from "vitest";
import { design } from "./vite.ts";

test("every environment builds CSS like the app, even one a framework pins to esnext", async () => {
  const config = await resolveConfig(
    {
      configFile: false,
      logLevel: "silent",
      plugins: [design()],
      build: { target: "esnext" },
      environments: { client: { build: { target: "esnext" } }, prerender: {}, ssr: {} },
    },
    "build",
  );
  const policies = Object.fromEntries(
    Object.entries(config.environments).map(([name, { build }]) => [name, { target: build.target, cssTarget: build.cssTarget, cssMinify: build.cssMinify, assetsInlineLimit: build.assetsInlineLimit }]),
  );
  const app = { target: "es2023", cssTarget: "es2023", cssMinify: "lightningcss", assetsInlineLimit: 0 };
  expect(policies).toEqual({ client: app, prerender: app, ssr: app });
});

test("a build whose root has its own public/ fails instead of dropping those files", async () => {
  const root = mkdtempSync(join(tmpdir(), "design-root-"));
  try {
    mkdirSync(join(root, "public"));
    writeFileSync(join(root, "public", "robots.txt"), "User-agent: *\n");
    await expect(resolveConfig({ root, configFile: false, logLevel: "silent", plugins: [design()] }, "build")).rejects.toThrow(
      `${join(root, "public")} would never be served`,
    );
  } finally {
    rmSync(root, { recursive: true, force: true });
  }
});
