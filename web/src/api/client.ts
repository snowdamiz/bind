import * as v from "valibot";

const API_ORIGIN = import.meta.env.VITE_BIND_API_ORIGIN ?? "";

export type ApiPath = `/v1/${string}`;

export function apiUrl(path: ApiPath): string {
  return API_ORIGIN + path;
}

export function apiSocketUrl(path: ApiPath): string {
  const url = new URL(apiUrl(path), window.location.href);
  url.protocol = url.protocol === "https:" ? "wss:" : "ws:";
  return url.href;
}

type ApiFailureReason =
  | { kind: "unreachable" }
  | { kind: "status"; status: number; code: string | null }
  | { kind: "contract"; detail: string };

export class ApiFailure extends Error {
  override readonly name = "ApiFailure";

  constructor(
    readonly path: ApiPath,
    readonly reason: ApiFailureReason,
    message: string,
  ) {
    super(message);
  }
}

const ErrorEnvelope = v.object({
  error: v.object({
    code: v.string(),
    message: v.string(),
    fix: v.optional(v.string()),
  }),
});

export type ApiErrorBody = v.InferOutput<typeof ErrorEnvelope>["error"];

type SendOptions = (
  | { method: "GET" }
  | { method: "POST"; json: Record<string, unknown>; csrfToken?: string }
) & { signal?: AbortSignal };

function headersFor(options: SendOptions): Record<string, string> {
  if (options.method === "GET") return { Accept: "application/json" };
  const json = { Accept: "application/json", "Content-Type": "application/json" };
  return options.csrfToken === undefined ? json : { ...json, "X-CSRF-Token": options.csrfToken };
}

export async function send(path: ApiPath, options: SendOptions = { method: "GET" }): Promise<Response> {
  try {
    return await fetch(apiUrl(path), {
      method: options.method,
      credentials: "include",
      headers: headersFor(options),
      body: options.method === "POST" ? JSON.stringify(options.json) : null,
      ...(options.signal ? { signal: options.signal } : {}),
    });
  } catch {
    throw new ApiFailure(path, { kind: "unreachable" }, `No answer from ${path}.`);
  }
}

export async function readBody<S extends v.GenericSchema>(
  path: ApiPath,
  response: Response,
  schema: S,
): Promise<v.InferOutput<S>> {
  let body: unknown;
  try {
    body = await response.json();
  } catch {
    throw new ApiFailure(path, { kind: "contract", detail: "the body is not JSON" }, `${path} did not answer with JSON.`);
  }
  const parsed = v.safeParse(schema, body);
  if (!parsed.success) {
    const detail = v.summarize(parsed.issues);
    throw new ApiFailure(path, { kind: "contract", detail }, `${path} answered in an unexpected shape: ${detail}`);
  }
  return parsed.output;
}

export async function readError(response: Response): Promise<ApiErrorBody | null> {
  try {
    const parsed = v.safeParse(ErrorEnvelope, await response.json());
    return parsed.success ? parsed.output.error : null;
  } catch {
    return null;
  }
}

export function unexpectedStatus(path: ApiPath, response: Response, error: ApiErrorBody | null): ApiFailure {
  return new ApiFailure(
    path,
    { kind: "status", status: response.status, code: error?.code ?? null },
    error?.message ?? `${path} answered ${response.status}.`,
  );
}
