import * as v from "valibot";
import { ApiFailure, readBody, readError, send, unexpectedStatus, type ApiPath } from "./client.ts";
import { decimal, Instant, U64_MAX } from "./wire.ts";

export const MAX_SAMPLES = 20;

const TemplateIdSchema = v.pipe(v.string(), v.regex(/^tpl_[A-Za-z0-9]+$/, "must be a tpl_ ID"), v.brand("TemplateId"));
export type TemplateId = v.InferOutput<typeof TemplateIdSchema>;

export function parseTemplateId(raw: string | undefined): TemplateId | null {
  const parsed = v.safeParse(TemplateIdSchema, raw);
  return parsed.success ? parsed.output : null;
}

const HOLE_CLASSES = ["word", "int", "float", "uuid", "hex", "ip", "time", "quoted", "json", "until", "rest"] as const;
const STATUSES = ["dormant", "provisional", "active", "retired"] as const;
const MATCH_KINDS = ["text", "object", "args"] as const;

const SkeletonPart = v.union([
  v.strictObject({ lit: v.pipe(v.string(), v.nonEmpty()) }),
  v.strictObject({ hole: v.pipe(v.string(), v.nonEmpty()), class: v.picklist(HOLE_CLASSES) }),
]);
export type SkeletonPart = v.InferOutput<typeof SkeletonPart>;

const Source = v.variant("kind", [
  v.object({ kind: v.literal("callsite"), path: v.pipe(v.string(), v.nonEmpty()), line: v.pipe(v.number(), v.integer(), v.minValue(1)) }),
  v.object({ kind: v.literal("sdk_template") }),
  v.object({ kind: v.literal("mined") }),
]);
export type TemplateSource = v.InferOutput<typeof Source>;

const EventTypeRef = v.object({ id: v.pipe(v.string(), v.regex(/^evt_[A-Za-z0-9]+$/, "must be an evt_ ID")), name: v.pipe(v.string(), v.nonEmpty()) });
type EventTypeRef = v.InferOutput<typeof EventTypeRef>;

const WireTemplate = v.object({
  id: TemplateIdSchema,
  status: v.picklist(STATUSES),
  event_type: v.nullable(EventTypeRef),
  source: Source,
  match_kind: v.picklist(MATCH_KINDS),
  skeleton: v.pipe(v.array(SkeletonPart), v.nonEmpty("must hold at least one part")),
  record_count: decimal(U64_MAX, "UInt64"),
  first_seen_at: v.nullable(Instant),
  last_seen_at: v.nullable(Instant),
});
type WireTemplate = v.InferOutput<typeof WireTemplate>;

export type TemplateStatus = (typeof STATUSES)[number];
export type MatchKind = (typeof MATCH_KINDS)[number];

// A dormant template is known from a call-site skeleton only, so it has no event type yet (section 5).
type Assignment = { status: "dormant"; eventType: null } | { status: Exclude<TemplateStatus, "dormant">; eventType: EventTypeRef };

export type Activity = { kind: "never_seen" } | { kind: "seen"; records: bigint; firstSeen: Date; lastSeen: Date };

export type Template = Assignment & {
  id: TemplateId;
  source: TemplateSource;
  matchKind: MatchKind;
  skeleton: SkeletonPart[];
  activity: Activity;
};

export type TemplateDetail = Template & { samples: string[] };

function toAssignment(w: WireTemplate): Assignment | string {
  if (w.status === "dormant") return w.event_type === null ? { status: "dormant", eventType: null } : "a dormant template has no event_type";
  return w.event_type === null ? `a ${w.status} template must name its event_type` : { status: w.status, eventType: w.event_type };
}

function toActivity(w: WireTemplate): Activity | string {
  const first = w.first_seen_at;
  const last = w.last_seen_at;
  if (first === null && last === null) {
    return w.record_count === "0" ? { kind: "never_seen" } : "a template with records must have first_seen_at and last_seen_at";
  }
  if (first === null || last === null) return "first_seen_at and last_seen_at must both be set or both be null";
  if (w.record_count === "0") return "a template with no records must have null first_seen_at and last_seen_at";
  if (last < first) return "last_seen_at must not be before first_seen_at";
  return { kind: "seen", records: BigInt(w.record_count), firstSeen: first, lastSeen: last };
}

type AddIssue = (issue: { message: string }) => void;

function toTemplate(w: WireTemplate, addIssue: AddIssue): Template | null {
  const assignment = toAssignment(w);
  const activity = toActivity(w);
  for (const problem of [assignment, activity]) {
    if (typeof problem === "string") addIssue({ message: `${w.id}: ${problem}` });
  }
  if (typeof assignment === "string" || typeof activity === "string") return null;
  return { ...assignment, id: w.id, source: w.source, matchKind: w.match_kind, skeleton: w.skeleton, activity };
}

const TemplateList = v.object({
  templates: v.pipe(
    v.array(v.pipe(WireTemplate, v.rawTransform(({ dataset, addIssue, NEVER }) => toTemplate(dataset.value, addIssue) ?? NEVER))),
    v.check((templates) => new Set(templates.map((t) => t.id)).size === templates.length, "each template must appear once"),
  ),
});

const TemplateAnswer = v.object({
  template: v.pipe(
    v.object({ ...WireTemplate.entries, samples: v.pipe(v.array(v.string()), v.maxLength(MAX_SAMPLES, `must hold at most ${MAX_SAMPLES} samples`)) }),
    v.rawTransform(({ dataset, addIssue, NEVER }): TemplateDetail => {
      const template = toTemplate(dataset.value, addIssue);
      if (!template) return NEVER;
      if (template.activity.kind === "never_seen" && dataset.value.samples.length > 0) {
        addIssue({ message: `${template.id}: a template with no records must have no samples` });
        return NEVER;
      }
      return { ...template, samples: dataset.value.samples };
    }),
  ),
});

const templatesPath = (projectId: string): ApiPath => `/v1/projects/${encodeURIComponent(projectId)}/registry/templates`;

export async function fetchTemplates(projectId: string): Promise<Template[]> {
  const path = templatesPath(projectId);
  const response = await send(path);
  if (!response.ok) throw unexpectedStatus(path, response, await readError(response));
  return (await readBody(path, response, TemplateList)).templates;
}

export type TemplateLookup = { kind: "found"; template: TemplateDetail } | { kind: "not_found" };

export async function fetchTemplate(projectId: string, id: TemplateId): Promise<TemplateLookup> {
  const path: ApiPath = `${templatesPath(projectId)}/${encodeURIComponent(id)}`;
  const response = await send(path);
  if (!response.ok) {
    const error = await readError(response);
    if (response.status === 404 && error?.code === "template_not_found") return { kind: "not_found" };
    throw unexpectedStatus(path, response, error);
  }
  const { template } = await readBody(path, response, TemplateAnswer);
  if (template.id !== id) {
    const detail = `the answer is template ${template.id}, not ${id}`;
    throw new ApiFailure(path, { kind: "contract", detail }, `${path} answered in an unexpected shape: ${detail}`);
  }
  return { kind: "found", template };
}
