import { readdir, readFile, rm } from "node:fs/promises";
import solid from "@astrojs/solid-js";
import { defineConfig } from "astro/config";
import { design } from "#design/vite";
import { siteUrl } from "./src/domain.ts";
import { FORMSPREE, parseWaitlist } from "./src/waitlist.ts";

// Only the build environment sets it, such as Cloudflare Pages. .env files do not.
const waitlist = parseWaitlist(process.env.PUBLIC_WAITLIST_FORM_ID);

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
    {
      // Solid renders the pages at build time, and its integration still emits a client bundle
      // for islands. The pages have none, so a script no page loads is dropped.
      name: "dipper:drop-unloaded-scripts",
      hooks: {
        "astro:build:done": async ({ dir, pages }) => {
          const html = await Promise.all(pages.map(({ pathname }) => readFile(new URL(`${pathname}index.html`, dir), "utf8")));
          const assets = new URL("_astro/", dir);
          for (const file of await readdir(assets)) {
            if (file.endsWith(".js") && !html.some((page) => page.includes(`/_astro/${file}`))) await rm(new URL(file, assets));
          }
        },
      },
    },
  ],
  // Astro writes script-src and style-src into a <meta> CSP on each page, with a hash for
  // every inline script and style it emits. The pages have no island, so the only script is
  // theme.js from 'self'. A <meta> CSP cannot carry frame-ancestors. The waitlist form posts to
  // Formspree only when a form ID is set.
  security: {
    csp: {
      directives: [
        "default-src 'self'",
        "img-src 'self' data:",
        "connect-src 'self'",
        "base-uri 'none'",
        waitlist.open ? `form-action 'self' ${FORMSPREE}` : "form-action 'self'",
        "object-src 'none'",
      ],
    },
  },
  server: { headers: { "Content-Security-Policy": "frame-ancestors 'none'" } },
  vite: { plugins: [design()], define: { __WAITLIST__: JSON.stringify(waitlist) } },
});
