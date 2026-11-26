import { describe, expect, it } from "vitest";
import { findStack, STACKS, stackSteps, type InstallContext } from "./stacks.ts";

const SERVER = "bsk_Srv12345_secretserverpart";
const PUBLIC = "bpk_Pub12345_publicdevicepart";

const context: InstallContext = {
  ingestOrigin: "https://ingest.example.com",
  service: "checkout",
  env: "staging",
  keys: { server: { id: "Srv12345", key: SERVER }, public: { id: "Pub12345", key: PUBLIC } },
};

const snippet = (id: string, c: InstallContext = context) =>
  stackSteps(findStack(id), c)
    .map((step) => step.code?.text ?? "")
    .join("\n");

describe("install snippets", () => {
  it("give server stacks the server key", () => {
    expect(snippet("node")).toContain(`export BIND_KEY="${SERVER}"`);
    expect(snippet("otel")).toContain(`Authorization=Bearer%20${SERVER}`);
  });

  it("never put the server key in a device app", () => {
    expect(snippet("swift")).toContain(`Bind.start(key: "${PUBLIC}", service: "checkout", env: "staging")`);
    expect(snippet("swift")).not.toContain(SERVER);
  });

  it("send OpenTelemetry logs to the project's ingest host", () => {
    expect(snippet("otel")).toContain(`OTEL_EXPORTER_OTLP_LOGS_ENDPOINT="https://ingest.example.com/otlp/v1/logs"`);
    expect(snippet("otel")).toContain(`OTEL_SERVICE_NAME="checkout"`);
  });

  it("show a placeholder once the keys are gone from memory", () => {
    const later = { ...context, keys: null };
    for (const stack of STACKS) {
      const text = snippet(stack.id, later);
      expect(text).not.toContain(SERVER);
      expect(text).not.toContain(PUBLIC);
    }
    expect(snippet("node", later)).toContain("<your server key>");
    expect(snippet("swift", later)).toContain("<your public key>");
  });

  it("fall back to Node for an unknown stack in the URL", () => {
    expect(findStack("cobol").id).toBe("node");
    expect(findStack(undefined).id).toBe("node");
  });
});
