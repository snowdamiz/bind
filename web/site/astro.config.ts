import { rm } from "node:fs/promises";
import solid from "@astrojs/solid-js";
import { defineConfig } from "astro/config";
import { design } from "#design/vite";
import { solidHydrationScriptHash } from "./csp.ts";
import { siteUrl } from "./src/domain.ts";

export default defineConfig({
  site: siteUrl,
  output: "static",
  build: { inlineStylesheets: "never" },
  markdown: { syntaxHighlight: false },
  integrations: [
    solid(),
    {
      // @astrojs/solid-js turns on the client build's .vite/manifest.json for prerendering.
      name: "dipper:drop-vite-manifest",
      hooks: { "astro:build:done": ({ dir }) => rm(new URL(".vite/", dir), { recursive: true, force: true }) },
    },
  ],
  // Astro writes script-src and style-src into a <meta> CSP on each page, with a hash for
  // every inline script and style it emits. A <meta> CSP cannot carry frame-ancestors.
  security: {
    csp: {
      directives: ["default-src 'self'", "img-src 'self' data:", "connect-src 'self'", "base-uri 'none'", "form-action 'self'", "object-src 'none'"],
      scriptDirective: { hashes: [solidHydrationScriptHash()] },
    },
  },
  server: { headers: { "Content-Security-Policy": "frame-ancestors 'none'" } },
  vite: { plugins: [design()] },
});
