import * as v from "valibot";
import { ApiFailure, readBody, readError, send, type ApiPath, type ApiErrorBody } from "./client.ts";
import { decimal, I64_MAX, Instant } from "./wire.ts";

const RuleId = v.pipe(v.string(), v.regex(/^alr_[A-Za-z0-9]{4,64}$/), v.brand("AlertRuleId"));
const Uuid = v.pipe(v.string(), v.regex(/^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/));
const IncidentId = v.pipe(Uuid, v.brand("IncidentId"));
const Version = v.pipe(decimal(I64_MAX, "an alert version"), v.check((value) => value !== "0"), v.brand("AlertRuleVersion"));
const Sequence = v.pipe(decimal(I64_MAX, "an incident event sequence"), v.check((value) => value !== "0"), v.brand("IncidentSequence"));
const Severity = v.picklist(["info", "warning", "critical"]);
const AlertType = v.picklist(["threshold", "change", "anomaly", "absence", "ingestion_stopped", "quota", "new_error_template", "drift"]);
const Metric = v.picklist(["error_count", "error_rate", "log_count", "event_count", "active_actors"]);
const Operator = v.picklist(["gt", "gte", "lt", "lte"]);
const AlertNumber = v.pipe(v.number(), v.finite());
const MetricValue = v.pipe(v.string(), v.regex(/^-?\d+(?:\.\d+)?(?:[eE][+-]?\d+)?$/));
const NullableInstant = v.nullable(Instant);
const NullableValue = v.nullable(MetricValue);
const Flaps = v.pipe(v.number(), v.integer(), v.minValue(0), v.maxValue(2_147_483_647));

const RuleIdentity = {
  id: RuleId,
  name: v.string(),
  severity: Severity,
  enabled: v.boolean(),
  window: v.string(),
  every: v.picklist(["1m", "5m", "15m", "1h"]),
  for: v.string(),
  delay: v.string(),
};

const ScopeLabel = v.pipe(v.string(), v.maxLength(256), v.check((value) => !value.includes("\0")));
const ThresholdQuery = v.strictObject({
  builtin: Metric,
  scope: v.optional(v.strictObject({ env: v.optional(ScopeLabel), service: v.optional(ScopeLabel) })),
  group_by: v.optional(v.strictTuple([])),
});
const ThresholdCondition = v.strictObject({
  measure: Metric,
  op: Operator,
  value: AlertNumber,
  resolve_value: AlertNumber,
});
const WireThreshold = v.looseObject({ ...ThresholdCondition.entries, value: MetricValue, resolve_value: MetricValue });

// Require every saved field to fit the editor's closed schema before offering a replacement save.
const EditableThreshold = v.pipe(v.strictObject({
  ...RuleIdentity,
  name: v.pipe(v.string(), v.nonEmpty(), v.maxLength(160), v.check((value) => !value.includes("\0"))),
  spec_version: v.literal(1),
  type: v.literal("threshold"),
  query: ThresholdQuery,
  condition: ThresholdCondition,
  resolve_after: v.optional(v.string()),
  no_data: v.optional(v.picklist(["keep", "ok"])),
  incident_per: v.optional(v.picklist(["rule", "instance"])),
  channels: v.optional(v.strictTuple([])),
  renotify: v.optional(v.nullable(v.string())),
  ownership: v.optional(v.strictObject({
    origin: v.literal("user"),
    pinned: v.boolean(),
    user_modified: v.array(v.string()),
  })),
  provenance: v.optional(v.strictObject({
    created_by: v.picklist(["user", "chat"]),
    run: v.optional(v.string()),
    thread: v.optional(v.string()),
    reason: v.optional(v.string()),
    archetype: v.optional(v.string()),
  })),
}), v.check(({ query, condition }) =>
  query.builtin === condition.measure
  && (query.builtin !== "active_actors" || query.scope?.service === undefined)
  && [condition.value, condition.resolve_value].every((number) => !Number.isInteger(number) || Number.isSafeInteger(number)),
));

const RuleSummary = v.object({ ...RuleIdentity, type: AlertType });
const Validation = v.object({ execution: v.picklist(["measured", "not_applicable"]) });
const StoredRule = v.object({
  version: Version,
  spec: v.pipe(v.looseObject(RuleSummary.entries), v.transform((value) => {
    const threshold = parse(WireThreshold, value.condition);
    return {
      summary: v.parse(RuleSummary, value),
      editor: threshold && parse(EditableThreshold, {
        ...value,
        condition: {
          ...threshold,
          value: readThresholdNumber(threshold.value),
          resolve_value: readThresholdNumber(threshold.resolve_value),
        },
      }),
      threshold,
      builtin: parse(v.object({ builtin: Metric }), value.query)?.builtin ?? null,
    };
  })),
  validation: Validation,
});
const RuleHead = v.object({ ...StoredRule.entries, created_at: Instant });
const SavedRule = v.object({ id: RuleId, version: Version });

const IncidentSummary = v.object({
  id: IncidentId,
  rule_id: RuleId,
  rule_version: Version,
  rule_name: v.optional(v.string()),
  severity: Severity,
  opened_at: Instant,
  resolved_at: NullableInstant,
  acknowledged_at: NullableInstant,
  acknowledged_by: v.nullable(Uuid),
  was_silenced: v.boolean(),
  flaps: Flaps,
  is_test: v.boolean(),
});
const Labels = v.record(v.string(), v.string());
const IncidentDetail = v.object({
  ...IncidentSummary.entries,
  rule_name: v.string(),
  firing_since: Instant,
  opening_value: NullableValue,
  peak_value: NullableValue,
  instances: v.array(v.object({ key: v.string(), labels: Labels, firing: v.boolean() })),
});
const IncidentEvent = v.object({
  sequence: Sequence,
  kind: v.picklist(["firing", "instance_firing", "instance_resolved", "resolved", "reopened", "acknowledged", "renotify"]),
  occurred_at: Instant,
  rule_version: v.nullable(Version),
  instance_key: v.nullable(v.string()),
  labels: v.nullable(Labels),
  value: NullableValue,
  actor_user_id: v.nullable(Uuid),
  window_id: v.nullable(Uuid),
  disposition: v.picklist(["none", "firing", "resolved", "renotify", "silenced", "grouped", "acknowledged", "not_due"]),
});
const Acknowledgement = v.object({
  id: IncidentId,
  acknowledged_at: Instant,
  acknowledged_by: Uuid,
  flaps: Flaps,
});

export type AlertRuleId = v.InferOutput<typeof RuleId>;
export type AlertRuleVersion = v.InferOutput<typeof Version>;
export type ThresholdSpec = v.InferOutput<typeof EditableThreshold>;
export type AlertRule = v.InferOutput<typeof StoredRule>;
export type AlertRuleHead = v.InferOutput<typeof RuleHead>;
export type AlertIncidentId = v.InferOutput<typeof IncidentId>;
export type AlertEventSequence = v.InferOutput<typeof Sequence>;
export type AlertIncident = v.InferOutput<typeof IncidentSummary>;
export type AlertIncidentDetail = v.InferOutput<typeof IncidentDetail>;
export type AlertIncidentEvent = v.InferOutput<typeof IncidentEvent>;

function parse<S extends v.GenericSchema>(schema: S, value: unknown): v.InferOutput<S> | null {
  const result = v.safeParse(schema, value);
  return result.success ? result.output : null;
}

export const readRuleId = (value: unknown) => parse(RuleId, value);
export const readIncidentId = (value: unknown) => parse(IncidentId, value);
export const readEventCursor = (value: unknown) => parse(Sequence, value);

function decimalKey(text: string) {
  const [mantissa = "", exponent = "0"] = text.toLowerCase().split("e");
  const [integer = "", fraction = ""] = mantissa.split(".");
  const digits = (integer + fraction).replace(/^(-?)0+(?=\d)/, "$1");
  const significant = digits.replace(/0+$/, "");
  if (significant === "" || significant === "-") return "0";
  return `${significant}e${Number(exponent) - fraction.length + digits.length - significant.length}`;
}

export function readThresholdNumber(text: string) {
  const number = Number(text);
  return Number.isFinite(number) && decimalKey(text) === decimalKey(String(number)) ? number : NaN;
}

export function newAlertRuleId(): AlertRuleId {
  return v.parse(RuleId, `alr_${crypto.randomUUID().replaceAll("-", "")}`);
}

function rulesPath(projectId: string): ApiPath {
  return `/v1/projects/${encodeURIComponent(projectId)}/alerts/rules`;
}

function incidentsPath(projectId: string): ApiPath {
  return `/v1/projects/${encodeURIComponent(projectId)}/alerts/incidents`;
}

export class AlertApiFailure extends ApiFailure {
  constructor(path: ApiPath, status: number, readonly error: ApiErrorBody | null) {
    super(path, { kind: "status", status, code: error?.code ?? null }, error?.message ?? `${path} answered ${status}.`);
  }
}

async function request<S extends v.GenericSchema>(
  path: ApiPath, schema: S, options?: Parameters<typeof send>[1], read = readBody,
): Promise<v.InferOutput<S>> {
  const response = await send(path, options);
  if (!response.ok) throw new AlertApiFailure(path, response.status, await readError(response));
  return read(path, response, schema);
}

const METRIC_VALUE_KEYS = new Set(["value", "resolve_value", "opening_value", "peak_value"]);

async function readMetricBody<S extends v.GenericSchema>(path: ApiPath, response: Response, schema: S): Promise<v.InferOutput<S>> {
  let body: unknown;
  try {
    // PostgreSQL sends metrics as JSON numbers. Keep the original decimal token for display and edit validation.
    body = JSON.parse(await response.text(), (key: string, value: unknown, context?: { source?: string }) =>
      typeof value === "number" && METRIC_VALUE_KEYS.has(key) ? context?.source ?? String(value) : value,
    );
  } catch {
    throw new ApiFailure(path, { kind: "contract", detail: "the body is not JSON" }, `${path} did not answer with JSON.`);
  }
  const parsed = v.safeParse(schema, body);
  if (parsed.success) return parsed.output;
  const detail = v.summarize(parsed.issues);
  throw new ApiFailure(path, { kind: "contract", detail }, `${path} answered in an unexpected shape: ${detail}`);
}

export async function fetchAlertEditorAccess(projectId: string) {
  // Alert mutations and the dashboard head use the same project editor predicate.
  const { can_edit } = await request(
    `/v1/projects/${encodeURIComponent(projectId)}/dashboard`, v.object({ can_edit: v.boolean() }),
  );
  return can_edit;
}

export async function fetchAlertRules(projectId: string) {
  return request(rulesPath(projectId), v.object({ rules: v.array(StoredRule) }), undefined, readMetricBody);
}

export async function fetchAlertRule(projectId: string, id: AlertRuleId) {
  return request(`${rulesPath(projectId)}/${id}`, RuleHead, undefined, readMetricBody);
}

export function validateThresholdSpec(spec: unknown) {
  return v.safeParse(EditableThreshold, spec);
}

export async function saveAlertRule(options: {
  projectId: string;
  spec: ThresholdSpec;
  expectedVersion: AlertRuleVersion | null;
  csrfToken: string;
}) {
  const { projectId, spec, expectedVersion, csrfToken } = options;
  return request(expectedVersion === null ? rulesPath(projectId) : `${rulesPath(projectId)}/${spec.id}`, SavedRule, {
    method: "POST", csrfToken, json: { expected_version: expectedVersion, spec },
  });
}

export async function fireAlertTest(options: {
  projectId: string;
  rule: AlertRuleId;
  expectedVersion: AlertRuleVersion;
  requestId: string;
  csrfToken: string;
}) {
  return request(`${rulesPath(options.projectId)}/${options.rule}/test-fire`, v.object({ incident_id: IncidentId }), {
    method: "POST", csrfToken: options.csrfToken,
    json: { expected_version: options.expectedVersion, request_id: options.requestId },
  });
}

const INCIDENT_FILTERS = ["rule_id", "state", "severity", "service", "from", "until"] as const;
export type IncidentFilters = Partial<Record<(typeof INCIDENT_FILTERS)[number], string>>;

export function readIncidentFilters(input: Readonly<Record<string, unknown>>): IncidentFilters {
  const filters: IncidentFilters = {};
  for (const key of INCIDENT_FILTERS) {
    const value = input[key];
    if (typeof value === "string" && value) filters[key] = value;
  }
  return filters;
}

export function incidentHistorySearch(filters: IncidentFilters, before: AlertIncidentId | null) {
  const parameters = new URLSearchParams();
  for (const key of INCIDENT_FILTERS) {
    const value = filters[key];
    if (value) parameters.set(key, value);
  }
  if (before) parameters.set("before", before);
  return parameters.size ? `?${parameters}` : "";
}

export async function fetchAlertIncidents(projectId: string, before: AlertIncidentId | null, filters: IncidentFilters = {}) {
  const path = incidentsPath(projectId);
  return request(`${path}${incidentHistorySearch(filters, before)}`,
    v.object({ incidents: v.array(IncidentSummary), next_before: v.nullable(IncidentId) }));
}

export async function fetchAlertIncident(projectId: string, incident: AlertIncidentId) {
  return request(`${incidentsPath(projectId)}/${incident}`, IncidentDetail, undefined, readMetricBody);
}

export async function fetchAlertEvents(projectId: string, incident: AlertIncidentId, after: AlertEventSequence | null) {
  const path = `${incidentsPath(projectId)}/${incident}/events` satisfies ApiPath;
  return request(after ? `${path}?after=${after}` : path, v.object({
    events: v.array(IncidentEvent), next_after: v.nullable(Sequence),
  }), undefined, readMetricBody);
}

export async function acknowledgeAlert(options: {
  projectId: string;
  incident: AlertIncidentId;
  expectedFlaps: number;
  csrfToken: string;
}) {
  return request(`${incidentsPath(options.projectId)}/${options.incident}/acknowledge`, Acknowledgement, {
    method: "POST", csrfToken: options.csrfToken,
    json: { expected_flaps: options.expectedFlaps },
  });
}
