import type { Plugin } from "vite";
import { createFixtureApi } from "./api.ts";

const BANNER = "Bind fixture API: /v1 is answered from memory by web/fixture/api.ts. This is not the real api.";

export function fixtureApi(): Plugin {
  const api = createFixtureApi();
  return {
    name: "bind-fixture-api",
    configureServer(server) {
      server.middlewares.use(api.middleware);
      server.httpServer?.on("upgrade", api.upgrade);
      server.config.logger.warn(BANNER);
    },
    configurePreviewServer(server) {
      server.middlewares.use(api.middleware);
      server.httpServer.on("upgrade", api.upgrade);
      server.config.logger.warn(BANNER);
    },
  };
}
