import { existsSync, readdirSync } from "node:fs";
import solid from "@solidjs/vite-plugin";
import { loadEnv } from "vite";
import { defineConfig } from "vitest/config";
import { fixtureApi } from "./fixture/plugin.ts";

function parseApiOrigin(raw: string | undefined): string {
  if (!raw) return "";
  const url = URL.canParse(raw) ? new URL(raw) : null;
  const origin = url && (url.protocol === "https:" || url.protocol === "http:") ? url.origin : null;
  if (origin !== raw) {
    throw new Error(`VITE_BIND_API_ORIGIN must be a bare origin such as https://api.example.com, got ${JSON.stringify(raw)}.`);
  }
  return origin;
}

function socketOrigin(apiOrigin: string): string {
  return apiOrigin.replace(/^http/, "ws");
}

function contentSecurityPolicy(apiOrigin: string): string {
  return [
    "default-src 'self'",
    "script-src 'self'",
    "style-src 'self'",
    "img-src 'self' data:",
    `connect-src 'self'${apiOrigin ? ` ${apiOrigin} ${socketOrigin(apiOrigin)}` : ""}`,
    "base-uri 'none'",
    "form-action 'self'",
    "frame-ancestors 'none'",
    "object-src 'none'",
  ].join("; ");
}

function fixturePages(): string[] {
  const root = "fixture/primitives";
  const stories = readdirSync(root, { withFileTypes: true })
    .filter((entry) => entry.isDirectory())
    .map((entry) => `${root}/${entry.name}/index.html`)
    .filter((path) => existsSync(path))
    .sort();
  return ["index.html", "fixture/charts.html", "fixture/chat/index.html", ...stories];
}

export default defineConfig(({ mode }) => {
  const env = loadEnv(mode, process.cwd(), ["VITE_", "BIND_"]);
  const apiOrigin = parseApiOrigin(env.VITE_BIND_API_ORIGIN);
  const apiProxy = env.BIND_API_PROXY;
  const useFixture = mode === "fixture";
  if (useFixture && (apiProxy || apiOrigin)) {
    throw new Error("--mode fixture answers /v1 itself. Unset BIND_API_PROXY and VITE_BIND_API_ORIGIN, or drop --mode fixture.");
  }
  const proxy = apiProxy ? { "/v1": { target: apiProxy, changeOrigin: false, ws: true } } : {};
  const headers = { "Content-Security-Policy": contentSecurityPolicy(apiOrigin) };

  return {
    plugins: [solid(), useFixture && fixtureApi()],
    build: { target: "es2023", ...(useFixture ? { rollupOptions: { input: fixturePages() } } : {}) },
    server: { proxy },
    preview: { proxy, headers },
    test: {
      environment: "node",
      include: ["src/**/*.test.ts"],
    },
  };
});
