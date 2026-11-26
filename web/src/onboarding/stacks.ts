import type { IngestKeys } from "../api/onboarding.ts";

export type InstallContext = {
  ingestOrigin: string;
  service: string;
  env: string;
  keys: IngestKeys | null;
};

type KeyType = keyof IngestKeys;

export type Step = { title: string; detail: string; code?: { label: string; text: string } };

type Stack = {
  id: string;
  label: string;
  hint: string;
  keyType: KeyType;
  steps: (context: InstallContext, key: string) => Step[];
};

const PLACEHOLDER: Record<KeyType, string> = { server: "<your server key>", public: "<your public key>" };

export const STACKS = [
  {
    id: "node",
    label: "Node",
    hint: "Node 20 and later, Bun and Deno",
    keyType: "server",
    steps: (c, key) => [
      { title: "Install the package", detail: "Run this in your project.", code: { label: "Install command", text: "npm install @bind/node" } },
      {
        title: "Put the key in your environment",
        detail: "This is a server key. Keep it with your other secrets and out of source control.",
        code: { label: "Environment variable", text: `export BIND_KEY="${key}"` },
      },
      {
        title: "Start Bind and write a log",
        detail: "Call init once when your app starts. A local run counts.",
        code: {
          label: "Node code",
          text: [
            `import { init, log } from "@bind/node";`,
            ``,
            `init({ key: process.env.BIND_KEY, service: "${c.service}", env: "${c.env}" });`,
            "log.info`Bind is connected`;",
          ].join("\n"),
        },
      },
    ],
  },
  {
    id: "swift",
    label: "Swift app",
    hint: "iOS and macOS apps",
    keyType: "public",
    steps: (c, key) => [
      {
        title: "Add the Bind package",
        detail: "In Xcode, choose File, then Add Package Dependencies, and add the Bind package to your app target.",
      },
      {
        title: "Start Bind when the app launches",
        detail: `Device apps use a public key. It can only send logs for the service ${c.service} in ${c.env}, and it cannot read anything.`,
        code: {
          label: "Swift code",
          text: [
            "import Bind",
            "",
            `Bind.start(key: "${key}", service: "${c.service}", env: "${c.env}")`,
            `Bind.log.info("Bind is connected")`,
          ].join("\n"),
        },
      },
    ],
  },
  {
    id: "otel",
    label: "OpenTelemetry",
    hint: "Any OTLP exporter or Collector",
    keyType: "server",
    steps: (c, key) => [
      {
        title: "Point your exporter at Bind",
        detail: "Every OpenTelemetry SDK and the Collector read these variables. Bind accepts OTLP over HTTP, as protobuf or JSON.",
        code: {
          label: "Environment variables",
          text: [
            `export OTEL_EXPORTER_OTLP_LOGS_ENDPOINT="${c.ingestOrigin}/otlp/v1/logs"`,
            `export OTEL_EXPORTER_OTLP_LOGS_PROTOCOL="http/protobuf"`,
            `export OTEL_EXPORTER_OTLP_LOGS_HEADERS="Authorization=Bearer%20${key}"`,
            `export OTEL_SERVICE_NAME="${c.service}"`,
            `export OTEL_RESOURCE_ATTRIBUTES="deployment.environment.name=${c.env}"`,
          ].join("\n"),
        },
      },
      { title: "Run your app", detail: "Start it with the logs exporter on, then write one log line. A local run counts." },
    ],
  },
] as const satisfies readonly Stack[];

type KnownStack = (typeof STACKS)[number];
export type StackId = KnownStack["id"];

export function findStack(id: unknown): KnownStack {
  return STACKS.find((stack) => stack.id === id) ?? STACKS[0];
}

export function stackSteps(stack: Stack, context: InstallContext): Step[] {
  const key = context.keys?.[stack.keyType].key ?? PLACEHOLDER[stack.keyType];
  return stack.steps(context, key);
}
