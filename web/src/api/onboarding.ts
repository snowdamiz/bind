import * as v from "valibot";
import { apiSocketUrl, readBody, readError, send, unexpectedStatus, type ApiErrorBody, type ApiPath } from "./client.ts";

export type OnboardingInput = {
  org: { name: string; slug: string };
  project: { name: string; slug: string };
  service: string;
  env: string;
};

const Ref = v.object({ id: v.string(), slug: v.pipe(v.string(), v.nonEmpty()), name: v.string() });

function ingestKey(prefix: "bsk" | "bpk") {
  const format = new RegExp(`^${prefix}_([0-9A-Za-z]{8})_[0-9A-Za-z]+$`);
  return v.pipe(
    v.object({ id: v.string(), key: v.pipe(v.string(), v.regex(format, `must be a ${prefix}_ key`)) }),
    v.check((k) => format.exec(k.key)?.[1] === k.id, "id must be the key ID inside the key"),
  );
}

const Created = v.object({
  org: Ref,
  project: Ref,
  env: v.string(),
  keys: v.object({ server: ingestKey("bsk"), public: ingestKey("bpk") }),
});

export type IngestKeys = v.InferOutput<typeof Created>["keys"];

export type OnboardingResult =
  | { kind: "created"; org: { slug: string }; project: { id: string; slug: string }; env: string; keys: IngestKeys }
  | { kind: "slug_taken"; error: ApiErrorBody }
  | { kind: "refused"; error: ApiErrorBody }
  | { kind: "signed_out" };

export async function createOnboarding(input: OnboardingInput, csrfToken: string): Promise<OnboardingResult> {
  const path = "/v1/onboarding";
  const response = await send(path, { method: "POST", json: input, csrfToken });
  if (response.ok) {
    const body = await readBody(path, response, Created);
    return { kind: "created", org: body.org, project: body.project, env: body.env, keys: body.keys };
  }
  if (response.status === 401) return { kind: "signed_out" };
  const error = await readError(response);
  if (response.status === 409 && error) return { kind: "slug_taken", error };
  if (error && response.status >= 400 && response.status < 500) return { kind: "refused", error };
  throw unexpectedStatus(path, response, error);
}

const Shape = v.variant("kind", [
  v.object({ kind: v.literal("matched"), file: v.string(), line: v.pipe(v.number(), v.integer(), v.minValue(1)) }),
  v.object({ kind: v.literal("unmatched") }),
  v.object({ kind: v.literal("no_repo") }),
]);

const RFC3339 = /^(\d{4}-\d{2}-\d{2})T(\d{2}:\d{2}:\d{2})(?:\.(\d{1,9}))?(Z|[+-]\d{2}:\d{2})$/;

const Instant = v.pipe(
  v.string(),
  v.regex(RFC3339, "must be an RFC 3339 time such as 2026-11-26T15:20:01.123Z"),
  v.transform((text) => {
    const [, date, time, fraction = "", zone] = RFC3339.exec(text) ?? [];
    return new Date(`${date}T${time}.${fraction.padEnd(3, "0").slice(0, 3)}${zone}`);
  }),
  v.check((date) => !Number.isNaN(date.getTime()), "must be a real date"),
);

const FirstRecord = v.object({
  received_at: Instant,
  service: v.string(),
  env: v.string(),
  release: v.nullable(v.string()),
  severity: v.pipe(v.number(), v.integer(), v.minValue(0), v.maxValue(24)),
  body: v.unknown(),
  shape: Shape,
});

export type FirstRecord = v.InferOutput<typeof FirstRecord>;
export type RecordShape = FirstRecord["shape"];

const BareOrigin = v.pipe(
  v.string(),
  v.check((text) => {
    if (!URL.canParse(text)) return false;
    const url = new URL(text);
    return (url.protocol === "https:" || url.protocol === "http:") && url.origin === text;
  }, "must be a bare http(s) origin, with no path"),
);

const InstallInfo = v.object({
  ingest_origin: BareOrigin,
  first_record: v.nullable(FirstRecord),
});

export type InstallInfo = { ingestOrigin: string; firstRecord: FirstRecord | null };

const installPath = (projectId: string): ApiPath => `/v1/projects/${encodeURIComponent(projectId)}/onboarding/install`;

export async function fetchInstallInfo(projectId: string): Promise<InstallInfo> {
  const path = installPath(projectId);
  const response = await send(path);
  if (!response.ok) throw unexpectedStatus(path, response, await readError(response));
  const body = await readBody(path, response, InstallInfo);
  return { ingestOrigin: body.ingest_origin, firstRecord: body.first_record };
}

const LiveMessage = v.object({ type: v.literal("install"), first_record: v.nullable(FirstRecord) });
const LiveEnvelope = v.object({ type: v.string() });

export type LiveStatus = "connecting" | "open" | "reconnecting";

type LiveHandlers = {
  onStatus: (status: LiveStatus) => void;
  onFirstRecord: (record: FirstRecord | null) => void;
};

const RETRY_MS = [1000, 2000, 5000, 10_000];

export function watchInstall(projectId: string, handlers: LiveHandlers): () => void {
  const url = apiSocketUrl(`${installPath(projectId)}/live`);
  let socket: WebSocket | null = null;
  let retry: ReturnType<typeof setTimeout> | undefined;
  let attempt = 0;
  let stopped = false;

  function connect() {
    handlers.onStatus(attempt === 0 ? "connecting" : "reconnecting");
    socket = new WebSocket(url);
    socket.onopen = () => {
      if (stopped) return;
      attempt = 0;
      handlers.onStatus("open");
    };
    socket.onmessage = (event) => {
      if (stopped) return;
      const message = parseMessage(event.data);
      if (message) handlers.onFirstRecord(message.first_record);
    };
    socket.onclose = () => {
      if (stopped) return;
      handlers.onStatus("reconnecting");
      retry = setTimeout(connect, RETRY_MS[Math.min(attempt, RETRY_MS.length - 1)]);
      attempt += 1;
    };
  }

  connect();
  return () => {
    stopped = true;
    clearTimeout(retry);
    if (!socket) return;
    socket.onopen = socket.onmessage = socket.onclose = null;
    socket.close();
  };
}

function parseMessage(data: unknown): v.InferOutput<typeof LiveMessage> | null {
  let json: unknown;
  try {
    json = JSON.parse(String(data));
  } catch {
    console.error("The onboarding live socket sent a message that is not JSON.");
    return null;
  }
  const envelope = v.safeParse(LiveEnvelope, json);
  if (!envelope.success || envelope.output.type !== "install") return null;
  const parsed = v.safeParse(LiveMessage, json);
  if (!parsed.success) {
    console.error(`The onboarding live socket sent an install message in an unexpected shape: ${v.summarize(parsed.issues)}`);
    return null;
  }
  return parsed.output;
}
