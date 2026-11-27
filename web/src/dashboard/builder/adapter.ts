import * as v from "valibot";
import { DashboardRevisionSchema, readRevision, type DashboardRevision } from "../../api/dashboard-history.ts";
import { isRfc3339Instant } from "../controls/index.ts";
import {
  SPEC_VERSION,
  type BuilderRegistryCatalog,
  type DashboardSnapshot,
} from "./spec.ts";
import {
  parseBuilderCatalog,
  validateDashboardSnapshot,
  type ValidationIssue,
  type ValidationResult,
} from "./validation.ts";

export type DashboardChangeOp =
  | "page_added"
  | "page_updated"
  | "page_deleted"
  | "page_reordered"
  | "page_pinned"
  | "section_added"
  | "section_updated"
  | "section_deleted"
  | "section_reordered"
  | "item_added"
  | "item_updated"
  | "item_deleted"
  | "item_moved"
  | "item_resized"
  | "item_pinned";

export type DashboardChangeRecord = {
  readonly op: DashboardChangeOp;
  readonly targetId: string;
  readonly reason: string;
};

export type DashboardDocument = {
  readonly revision: DashboardRevision | null;
  readonly updatedAt: string | null;
  readonly snapshot: DashboardSnapshot;
  readonly catalog: BuilderRegistryCatalog;
};

export type LoadDashboardResult =
  | { readonly kind: "ok"; readonly document: DashboardDocument }
  | { readonly kind: "error"; readonly message: string; readonly code?: string; readonly retryable: boolean };

export type SaveDashboardRequest = {
  readonly projectId: string;
  readonly expectedRevision: DashboardRevision | null;
  readonly snapshot: DashboardSnapshot;
  readonly summary: string;
  readonly changes: readonly DashboardChangeRecord[];
};

export type SaveDashboardResult =
  | { readonly kind: "saved"; readonly document: DashboardDocument & { readonly revision: DashboardRevision } }
  | {
      readonly kind: "stale_revision";
      readonly currentRevision: DashboardRevision | null;
      readonly serverDocument?: DashboardDocument;
      readonly message: string;
    }
  | {
      readonly kind: "validation_error";
      readonly message: string;
      readonly issues: readonly ValidationIssue[];
    }
  | {
      readonly kind: "error";
      readonly message: string;
      readonly code?: string;
      readonly retryable: boolean;
    };

/**
 * Narrowly typed persistence boundary for the dashboard builder.
 */
export type DashboardBuilderAdapter = {
  readonly load: (projectId: string, signal?: AbortSignal) => Promise<LoadDashboardResult>;
  readonly save: (request: SaveDashboardRequest, signal?: AbortSignal) => Promise<SaveDashboardResult>;
};

const RevisionSchema = v.nullable(DashboardRevisionSchema);

const UpdatedAtSchema = v.nullable(
  v.pipe(
    v.string(),
    v.check((value) => isRfc3339Instant(value), "updatedAt must be an RFC 3339 timestamp."),
  ),
);

const DocumentEnvelopeSchema = v.object({
  revision: RevisionSchema,
  updatedAt: UpdatedAtSchema,
  snapshot: v.unknown(),
  catalog: v.unknown(),
});

const ValidationIssueSchema = v.object({
  path: v.string(),
  message: v.string(),
});

export function parseDashboardDocument(raw: unknown): ValidationResult<DashboardDocument> {
  const envelope = v.safeParse(DocumentEnvelopeSchema, raw);
  if (!envelope.success) {
    return {
      ok: false,
      issues: envelope.issues.map((issue) => ({
        path: issue.path?.map((part) => String(part.key)).join(".") || "document",
        message: issue.message,
      })),
    };
  }

  const catalogResult = parseBuilderCatalog(envelope.output.catalog);
  if (!catalogResult.ok) return catalogResult;

  const snapshotResult = validateDashboardSnapshot(envelope.output.snapshot);
  if (!snapshotResult.ok) return snapshotResult;

  return {
    ok: true,
    value: {
      revision: envelope.output.revision,
      updatedAt: envelope.output.updatedAt,
      snapshot: snapshotResult.value,
      catalog: catalogResult.value,
    },
  };
}

export function parseLoadDashboardResult(raw: unknown): LoadDashboardResult {
  if (typeof raw !== "object" || raw === null || !("kind" in raw)) {
    return {
      kind: "error",
      code: "contract_error",
      message: "Dashboard loader returned an invalid response envelope.",
      retryable: true,
    };
  }
  const kind = (raw as { kind: unknown }).kind;
  if (kind === "ok") {
    const parsed = parseDashboardDocument((raw as { document?: unknown }).document);
    if (!parsed.ok) {
      return {
        kind: "error",
        code: "contract_error",
        message: `Loaded dashboard failed contract validation (${parsed.issues[0]?.path}: ${parsed.issues[0]?.message}).`,
        retryable: true,
      };
    }
    return { kind: "ok", document: parsed.value };
  }
  if (kind === "error") {
    const record = raw as { message?: unknown; code?: unknown; retryable?: unknown };
    return {
      kind: "error",
      message: typeof record.message === "string" && record.message.trim() ? record.message : "Could not load dashboard.",
      ...(typeof record.code === "string" ? { code: record.code } : {}),
      retryable: typeof record.retryable === "boolean" ? record.retryable : true,
    };
  }
  return {
    kind: "error",
    code: "contract_error",
    message: `Unexpected dashboard loader result kind "${String(kind)}".`,
    retryable: true,
  };
}

export function parseSaveDashboardResult(raw: unknown): SaveDashboardResult {
  if (typeof raw !== "object" || raw === null || !("kind" in raw)) {
    return {
      kind: "error",
      code: "contract_error",
      message: "Dashboard save returned an invalid response envelope.",
      retryable: true,
    };
  }
  const record = raw as Record<string, unknown>;
  switch (record.kind) {
    case "saved": {
      const parsed = parseDashboardDocument(record.document);
      if (!parsed.ok) {
        return {
          kind: "error",
          code: "contract_error",
          message: `Saved dashboard response failed contract validation (${parsed.issues[0]?.path}: ${parsed.issues[0]?.message}).`,
          retryable: true,
        };
      }
      const { revision } = parsed.value;
      if (!revision) {
        return {
          kind: "error",
          code: "contract_error",
          message: "The save response is missing a published revision.",
          retryable: true,
        };
      }
      return { kind: "saved", document: { ...parsed.value, revision } };
    }
    case "stale_revision": {
      const revision = v.safeParse(RevisionSchema, record.currentRevision);
      if (!revision.success) {
        return {
          kind: "error",
          code: "contract_error",
          message: "Stale revision response was missing a valid currentRevision.",
          retryable: true,
        };
      }
      const rev = revision.output;
      let serverDocument: DashboardDocument | undefined;
      if (record.serverDocument !== undefined) {
        const parsed = parseDashboardDocument(record.serverDocument);
        if (parsed.ok) serverDocument = parsed.value;
      }
      return {
        kind: "stale_revision",
        currentRevision: rev,
        ...(serverDocument ? { serverDocument } : {}),
        message:
          typeof record.message === "string" && record.message.trim()
            ? record.message
            : `Dashboard changed on the server (now at revision ${rev}).`,
      };
    }
    case "validation_error": {
      const issuesParsed = v.safeParse(v.array(ValidationIssueSchema), record.issues);
      return {
        kind: "validation_error",
        message:
          typeof record.message === "string" && record.message.trim()
            ? record.message
            : "Dashboard validation failed.",
        issues: issuesParsed.success ? issuesParsed.output : [],
      };
    }
    case "error": {
      return {
        kind: "error",
        message:
          typeof record.message === "string" && record.message.trim()
            ? record.message
            : "Could not save dashboard.",
        ...(typeof record.code === "string" ? { code: record.code } : {}),
        retryable: typeof record.retryable === "boolean" ? record.retryable : true,
      };
    }
    default:
      return {
        kind: "error",
        code: "contract_error",
        message: `Unexpected dashboard save result kind "${String(record.kind)}".`,
        retryable: true,
      };
  }
}

export type MemoryAdapterOptions = {
  readonly initialRevision?: DashboardRevision | null;
  readonly initialSnapshot?: DashboardSnapshot;
  readonly catalog: BuilderRegistryCatalog;
  readonly now?: () => string;
};

export type MemoryDashboardAdapter = DashboardBuilderAdapter & {
  readonly getCurrentDocument: () => DashboardDocument;
  readonly advanceServerRevision: (updater: (current: DashboardSnapshot) => DashboardSnapshot) => DashboardDocument;
};

function nextRevision(revision: DashboardRevision | null): DashboardRevision {
  const next = readRevision(String(BigInt(revision ?? "0") + 1n));
  if (!next) throw new RangeError("Dashboard revision exceeds the supported range.");
  return next;
}

export function createMemoryDashboardAdapter(options: MemoryAdapterOptions): MemoryDashboardAdapter {
  const now = options.now ?? (() => new Date().toISOString());
  let current: DashboardDocument = {
    revision: options.initialRevision ?? null,
    updatedAt: options.initialRevision ? now() : null,
    snapshot: options.initialSnapshot ?? { spec_version: SPEC_VERSION, pages: [], items: [] },
    catalog: options.catalog,
  };

  return {
    getCurrentDocument: () => structuredClone(current),
    advanceServerRevision: (updater) => {
      const nextSnapshot = updater(structuredClone(current.snapshot));
      current = {
        ...current,
        revision: nextRevision(current.revision),
        updatedAt: now(),
        snapshot: nextSnapshot,
      };
      return structuredClone(current);
    },
    async load(_projectId, signal) {
      if (signal?.aborted) {
        return { kind: "error", code: "aborted", message: "Load cancelled.", retryable: true };
      }
      return { kind: "ok", document: structuredClone(current) };
    },
    async save(request, signal) {
      if (signal?.aborted) {
        return { kind: "error", code: "aborted", message: "Save cancelled.", retryable: true };
      }
      const checked = validateDashboardSnapshot(request.snapshot, current.catalog);
      if (!checked.ok) {
        return {
          kind: "validation_error",
          message: "Dashboard failed validation before saving.",
          issues: checked.issues,
        };
      }
      if (request.expectedRevision !== current.revision) {
        return {
          kind: "stale_revision",
          currentRevision: current.revision,
          serverDocument: structuredClone(current),
          message: "The dashboard head changed. Reload the latest snapshot before saving.",
        };
      }
      const revision = nextRevision(current.revision);
      current = {
        ...current,
        revision,
        updatedAt: now(),
        snapshot: structuredClone(checked.value),
      };
      return { kind: "saved", document: { ...structuredClone(current), revision } };
    },
  };
}
