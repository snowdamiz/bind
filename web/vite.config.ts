import solid from "@solidjs/vite-plugin";
import { design } from "#design/vite";
import { loadEnv } from "vite";
import { defineConfig } from "vitest/config";
import { fixtureApi } from "./fixture/plugin.ts";

function parseApiOrigin(raw: string | undefined): string {
  if (!raw) return "";
  const origin = URL.canParse(raw) ? new URL(raw).origin : null;
  if (origin !== raw) {
    throw new Error(`VITE_BIND_API_ORIGIN must be a bare origin such as https://api.example.com, got ${JSON.stringify(raw)}.`);
  }
  return origin;
}

function contentSecurityPolicy(apiOrigin: string): string {
  return [
    "default-src 'self'",
    "script-src 'self'",
    "style-src 'self'",
    "img-src 'self' data:",
    `connect-src 'self'${apiOrigin ? ` ${apiOrigin}` : ""}`,
    "base-uri 'none'",
    "form-action 'self'",
    "frame-ancestors 'none'",
    "object-src 'none'",
  ].join("; ");
}

export default defineConfig(({ mode }) => {
  const env = loadEnv(mode, process.cwd(), ["VITE_", "BIND_"]);
  const apiOrigin = parseApiOrigin(env.VITE_BIND_API_ORIGIN);
  const apiProxy = env.BIND_API_PROXY;
  const useFixture = mode === "fixture";
  if (useFixture && (apiProxy || apiOrigin)) {
    throw new Error("--mode fixture answers /v1 itself. Unset BIND_API_PROXY and VITE_BIND_API_ORIGIN, or drop --mode fixture.");
  }
  const proxy = apiProxy ? { "/v1": { target: apiProxy, changeOrigin: false } } : {};
  const headers = { "Content-Security-Policy": contentSecurityPolicy(apiOrigin) };

  return {
    plugins: [solid(), design(), useFixture && fixtureApi()],
    server: { proxy },
    preview: { proxy, headers },
    test: {
      environment: "node",
      include: ["src/**/*.test.ts", "design/**/*.test.ts", "site/src/**/*.test.ts"],
    },
  };
});
