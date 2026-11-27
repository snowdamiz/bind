import { createEffect, createMemo, createSignal, For, Show } from "solid-js";
import xIcon from "lucide-static/icons/x.svg?raw";
import type { NumberFormat } from "../charts/format.ts";
import {
  BUILTIN_GROUP_BY_DIMENSIONS,
  DEFAULT_TIME_RANGE_PRESETS,
  isFieldId,
  isProjectSource,
  type Aggregation,
  type BuiltinGroupByDimension,
  type DisplayPrimitive,
  type EventGroupByDimension,
  type EventTypeId,
  type FieldId,
  type QueryIr,
  type QueryKind,
  type RelativeDuration,
  type RetentionPeriod,
} from "../controls/index.ts";
import {
  ANNOTATION_SOURCES,
  ANNOTATION_SOURCE_LABELS,
  DISPLAY_PRIMITIVES,
  PRIMITIVE_LABELS,
  type AnnotationSource,
  type EntityRef,
  type ItemLink,
} from "../inspect/index.ts";
import { Button } from "../../ui/button.tsx";
import { Icon } from "../../ui/icon.tsx";
import { Notice } from "../../ui/notice.tsx";
import {
  DEFAULT_LAYOUT_BY_PRIMITIVE,
  activeCatalogEvents,
  activeFieldsForEvent,
  buildDefaultItemForPrimitive,
} from "./defaults.ts";
import {
  ALLOWED_QUERY_KINDS_BY_PRIMITIVE,
  BUILTIN_GROUP_BY_LABELS,
  MAX_LAYOUT_H,
  MAX_LAYOUT_W,
  MIN_LAYOUT_H,
  MIN_LAYOUT_W,
  NUMERIC_AGGREGATIONS,
  type AlertIncidentStateConfig,
  type AlertRuleId,
  type BarOrientation,
  type BuilderRegistryCatalog,
  type GoodDirection,
  type ItemSpec,
  type PageId,
  type PageSpec,
  type ScaleType,
  type TimeseriesStyleConfig,
} from "./spec.ts";
import { validateItemSpec, type ValidationIssue } from "./validation.ts";
import { applyFormValues } from "./form-values.ts";
import styles from "./builder.module.css";

const NUMBER_FORMATS: readonly { readonly value: NumberFormat; readonly label: string }[] = [
  { value: "number", label: "Number" },
  { value: "currency_usd", label: "USD currency ($)" },
  { value: "percent", label: "Percent (%)" },
  { value: "duration_ms", label: "Duration (ms / s)" },
  { value: "bytes", label: "Bytes (KiB / MiB)" },
];

const AGGREGATIONS: readonly { readonly value: Aggregation; readonly label: string }[] = [
  { value: "count", label: "Count" },
  { value: "count_distinct", label: "Count distinct" },
  { value: "sum", label: "Sum" },
  { value: "avg", label: "Average" },
  { value: "min", label: "Min" },
  { value: "max", label: "Max" },
  { value: "p50", label: "p50" },
  { value: "p90", label: "p90" },
  { value: "p95", label: "p95" },
  { value: "p99", label: "p99" },
  { value: "rate", label: "Rate" },
];

const ALERT_STATE_OPTIONS: readonly AlertIncidentStateConfig[] = [
  "firing",
  "acknowledged",
  "resolved",
];

export type ItemFormProps = {
  readonly open: boolean;
  readonly mode: "create" | "edit";
  readonly initialItem: ItemSpec | null;
  readonly sectionTitle: string;
  readonly existingItemIds: ReadonlySet<string>;
  readonly pages: readonly PageSpec[];
  readonly catalog: BuilderRegistryCatalog;
  readonly onSave: (item: ItemSpec) => void;
  readonly onCancel: () => void;
};

type LinkMode = "none" | "logs" | "entity_timeline" | "page";

export function ItemForm(props: ItemFormProps) {
  const [title, setTitle] = createSignal("");
  const [description, setDescription] = createSignal("");
  const [primitive, setPrimitive] = createSignal<DisplayPrimitive>("metric_tile");
  const [queryKind, setQueryKind] = createSignal<QueryKind>("scalar");

  // Query state
  const [sourceValue, setSourceValue] = createSignal<string>("__project__");
  const [measureName, setMeasureName] = createSignal("total");
  const [measureAgg, setMeasureAgg] = createSignal<Aggregation>("count");
  const [measureField, setMeasureField] = createSignal<string>("");
  const [groupBy1, setGroupBy1] = createSignal<string>("");
  const [groupBy2, setGroupBy2] = createSignal<string>("env");
  const [timeRange, setTimeRange] = createSignal<RelativeDuration>("24h");
  const [comparePrev, setComparePrev] = createSignal(false);
  const [logSearchText, setLogSearchText] = createSignal("");

  // Funnel / Retention / Distribution / Entity state
  const [funnelStep1, setFunnelStep1] = createSignal<string>("");
  const [funnelStep2, setFunnelStep2] = createSignal<string>("");
  const [funnelWindow, setFunnelWindow] = createSignal<RelativeDuration>("1h");
  const [retentionPeriod, setRetentionPeriod] = createSignal<RetentionPeriod>("day");
  const [retentionPeriods, setRetentionPeriods] = createSignal(7);
  const [distField, setDistField] = createSignal<string>("");
  const [distBuckets, setDistBuckets] = createSignal(12);
  const [distScale, setDistScale] = createSignal<ScaleType>("linear");
  const [entityRef, setEntityRef] = createSignal<EntityRef>("actor");

  // Primitive-specific config state
  const [valueFormat, setValueFormat] = createSignal<NumberFormat>("number");
  const [goodDirection, setGoodDirection] = createSignal<GoodDirection>("up");
  const [sparkline, setSparkline] = createSignal(false);
  const [tsStyle, setTsStyle] = createSignal<TimeseriesStyleConfig>("area");
  const [tsStack, setTsStack] = createSignal(false);
  const [tsAnnotations, setTsAnnotations] = createSignal<readonly AnnotationSource[]>(["deploys"]);
  const [barOrientation, setBarOrientation] = createSignal<BarOrientation>("horizontal");
  const [barLimit, setBarLimit] = createSignal(8);
  const [barOtherBucket, setBarOtherBucket] = createSignal(true);
  const [barShowShare, setBarShowShare] = createSignal(false);
  const [logLive, setLogLive] = createSignal(false);
  const [logWrap, setLogWrap] = createSignal(false);
  const [alertRules, setAlertRules] = createSignal<readonly AlertRuleId[]>([]);
  const [alertStates, setAlertStates] = createSignal<readonly AlertIncidentStateConfig[]>([
    "firing",
    "acknowledged",
  ]);
  const [noteText, setNoteText] = createSignal("Observed events in selected window: {{total}}.");
  const [noteBindScalar, setNoteBindScalar] = createSignal(true);

  // Drill-down link
  const [linkMode, setLinkMode] = createSignal<LinkMode>("none");
  const [linkPageId, setLinkPageId] = createSignal<string>("");

  // 12-column grid layout & ownership
  const [layoutW, setLayoutW] = createSignal(4);
  const [layoutH, setLayoutH] = createSignal(2);
  const [pinned, setPinned] = createSignal(false);
  const [issues, setIssues] = createSignal<readonly ValidationIssue[]>([]);

  let titleInput: HTMLInputElement | undefined;
  let restoreFocusTo: HTMLElement | null = null;
  let initialValues: ItemSpec | undefined;

  const activeEvents = createMemo(() => activeCatalogEvents(props.catalog));
  const selectedEvent = createMemo(() =>
    props.catalog.events.find((e) => e.id === sourceValue()),
  );
  const selectableFields = createMemo(() => activeFieldsForEvent(selectedEvent()));
  const allowedKinds = createMemo(() => ALLOWED_QUERY_KINDS_BY_PRIMITIVE[primitive()]);
  const pageIds = createMemo(() => new Set<string>(props.pages.map((p) => p.id)));

  const groupDimensionOptions = createMemo(() => {
    const builtins = BUILTIN_GROUP_BY_DIMENSIONS.map((dim) => ({
      value: dim as string,
      label: BUILTIN_GROUP_BY_LABELS[dim],
    }));
    if (sourceValue() === "__project__") return builtins;
    const eventFields = selectableFields().map((field) => ({
      value: field.id as string,
      label: `${field.label} (${field.name})`,
    }));
    return [...eventFields, ...builtins];
  });

  function hydrateFromItem(item: ItemSpec) {
    setTitle(item.title);
    setDescription(item.description ?? "");
    setPrimitive(item.primitive);
    setLayoutW(item.layout.w);
    setLayoutH(item.layout.h);
    setPinned(item.ownership.pinned);

    if (item.link) {
      setLinkMode(item.link.to);
      setLinkPageId(item.link.to === "page" ? item.link.page : props.pages[0]?.id ?? "");
    } else {
      setLinkMode("none");
      setLinkPageId(props.pages[0]?.id ?? "");
    }

    if (item.query) {
      setQueryKind(item.query.kind);
      if (item.query.kind === "logs" || isProjectSource(item.query.source)) {
        setSourceValue("__project__");
      } else if ("event" in item.query.source) {
        setSourceValue(item.query.source.event);
      } else {
        setSourceValue(item.query.source.events[0] ?? activeEvents()[0]?.id ?? "__project__");
      }

      const t = item.query.time;
      if (t && "range" in t) setTimeRange(t.range);
      else setTimeRange("24h");
      setComparePrev(Boolean(t && "compare" in t && t.compare === "previous_period"));

      if ("measures" in item.query && item.query.measures.length > 0) {
        const first = item.query.measures[0]!;
        setMeasureName(first.name);
        if ("agg" in first) {
          setMeasureAgg(first.agg);
          setMeasureField(first.field ?? "");
        } else {
          setMeasureAgg("count");
          setMeasureField("");
        }
      }

      if ("group_by" in item.query && item.query.group_by) {
        setGroupBy1(item.query.group_by[0] ?? "");
        setGroupBy2(item.query.group_by[1] ?? "env");
      } else {
        setGroupBy1("");
        setGroupBy2("env");
      }

      if (item.query.kind === "logs") {
        setLogSearchText(item.query.text ?? "");
      }
      if (item.query.kind === "funnel") {
        setFunnelStep1(item.query.steps[0]?.event ?? activeEvents()[0]?.id ?? "");
        setFunnelStep2(item.query.steps[1]?.event ?? activeEvents()[1]?.id ?? activeEvents()[0]?.id ?? "");
        setFunnelWindow(item.query.window);
        setEntityRef(item.query.entity ?? "actor");
      }
      if (item.query.kind === "retention") {
        setRetentionPeriod(item.query.period);
        setRetentionPeriods(item.query.periods);
        setEntityRef(item.query.entity ?? "actor");
      }
      if (item.query.kind === "distribution") {
        setDistField(item.query.field);
        setDistBuckets(item.query.buckets ?? 12);
      }
      if (item.query.kind === "entities" || item.query.kind === "entity_timeline") {
        setEntityRef(item.query.entity);
      }
    } else {
      setSourceValue(activeEvents()[0]?.id ?? "__project__");
      setTimeRange("24h");
      setComparePrev(false);
    }

    switch (item.primitive) {
      case "metric_tile":
        setValueFormat(item.config.format ?? "number");
        setGoodDirection(item.config.good_direction ?? "up");
        setComparePrev(item.config.compare === "previous_period");
        setSparkline(Boolean(item.config.sparkline));
        break;
      case "timeseries":
        setTsStyle(item.config.style ?? "area");
        setTsStack(Boolean(item.config.stack));
        setValueFormat(item.config.y_format ?? "number");
        setTsAnnotations(item.config.annotations ? [...item.config.annotations] : []);
        break;
      case "bar":
        setBarOrientation(item.config.orientation ?? "horizontal");
        setBarLimit(item.config.limit ?? 8);
        setBarOtherBucket(item.config.other_bucket !== false);
        setValueFormat(item.config.format ?? "number");
        setBarShowShare(Boolean(item.config.show_share));
        break;
      case "distribution":
        setDistBuckets(item.config.buckets ?? 12);
        setDistScale(item.config.scale ?? "linear");
        setValueFormat(item.config.format ?? "number");
        break;
      case "heatmap":
        setGroupBy1(item.config.x);
        setGroupBy2(item.config.y);
        setDistScale(item.config.scale ?? "linear");
        setValueFormat(item.config.format ?? "number");
        break;
      case "log_stream":
        setLogLive(Boolean(item.config.live));
        setLogWrap(Boolean(item.config.wrap));
        break;
      case "alert_list":
        setAlertRules(item.config.rules ? [...item.config.rules] : []);
        setAlertStates(item.config.states ? [...item.config.states] : ["firing", "acknowledged"]);
        break;
      case "note":
        setNoteText(item.config.text);
        setNoteBindScalar(Boolean(item.config.bindings && Object.keys(item.config.bindings).length > 0));
        break;
      case "entity_list":
      case "entity_timeline":
        setEntityRef(item.config.entity);
        break;
      case "retention":
        setRetentionPeriod(item.config.period ?? "day");
        setRetentionPeriods(item.config.periods_shown ?? 7);
        break;
      case "funnel":
        setFunnelWindow(item.config.window ?? "1h");
        break;
      case "table":
        break;
    }
  }

  createEffect(
    () => ({ open: props.open, mode: props.mode, item: props.initialItem }),
    ({ open, mode, item }) => {
      if (!open) {
        if (restoreFocusTo) {
          const target = restoreFocusTo;
          restoreFocusTo = null;
          if (target.isConnected) queueMicrotask(() => target.focus());
        }
        return;
      }

      if (!restoreFocusTo && document.activeElement instanceof HTMLElement && document.activeElement !== document.body) {
        restoreFocusTo = document.activeElement;
      }

      setIssues([]);
      initialValues = undefined;
      if (mode === "edit" && item) {
        hydrateFromItem(item);
      } else {
        const fresh = buildDefaultItemForPrimitive("metric_tile", props.catalog, {
          title: "",
          existingItemIds: props.existingItemIds,
        });
        hydrateFromItem(fresh);
        setTitle("");
      }

      queueMicrotask(() => {
        if (!props.open || props.initialItem !== item) return;
        if (mode === "edit" && item) initialValues = buildCandidate();
        titleInput?.focus();
      });

      const onKeyDown = (event: KeyboardEvent) => {
        if (event.key === "Escape") {
          event.preventDefault();
          props.onCancel();
        }
      };
      window.addEventListener("keydown", onKeyDown);
      return () => window.removeEventListener("keydown", onKeyDown);
    },
  );

  function handlePrimitiveChange(nextPrimitive: DisplayPrimitive) {
    const keepTitle = title();
    const keepDescription = description();
    const keepPinned = pinned();
    const template = buildDefaultItemForPrimitive(nextPrimitive, props.catalog, {
      id: props.initialItem?.id,
      title: keepTitle || PRIMITIVE_LABELS[nextPrimitive],
      description: keepDescription || undefined,
      layout: props.mode === "edit" ? { w: layoutW(), h: layoutH() } : DEFAULT_LAYOUT_BY_PRIMITIVE[nextPrimitive],
      pinned: keepPinned,
      existingItemIds: props.existingItemIds,
    });
    hydrateFromItem(template);
    setTitle(keepTitle);
    setDescription(keepDescription);
    setIssues([]);
  }

  function handleSourceChange(nextSource: string) {
    setSourceValue(nextSource);
    if (nextSource === "__project__") {
      if (isFieldId(measureField())) setMeasureField("");
      if (NUMERIC_AGGREGATIONS.has(measureAgg())) setMeasureAgg("count");
      if (isFieldId(groupBy1())) setGroupBy1("service");
      if (isFieldId(groupBy2())) setGroupBy2("env");
    } else {
      const ev = props.catalog.events.find((e) => e.id === nextSource);
      const numField = activeFieldsForEvent(ev).find((f) => f.type === "number" || f.type === "money");
      if (NUMERIC_AGGREGATIONS.has(measureAgg()) && numField) {
        setMeasureField(numField.id);
      }
      if (primitive() === "distribution" && numField) {
        setDistField(numField.id);
      }
    }
  }

  function toggleAnnotation(source: AnnotationSource) {
    setTsAnnotations((prev) =>
      prev.includes(source) ? prev.filter((a) => a !== source) : [...prev, source],
    );
  }

  function toggleAlertRule(ruleId: AlertRuleId) {
    setAlertRules((prev) =>
      prev.includes(ruleId) ? prev.filter((r) => r !== ruleId) : [...prev, ruleId],
    );
  }

  function toggleAlertState(state: AlertIncidentStateConfig) {
    setAlertStates((prev) =>
      prev.includes(state) ? prev.filter((s) => s !== state) : [...prev, state],
    );
  }

  function buildLink(): ItemLink | undefined {
    switch (linkMode()) {
      case "none":
        return undefined;
      case "logs":
        return { to: "logs", filters_from: ["time", "scope", "group"] };
      case "entity_timeline":
        return { to: "entity_timeline", entity: entityRef(), filters_from: ["time", "entity"] };
      case "page":
        return {
          to: "page",
          page: (linkPageId() || props.pages[0]?.id || "pg_01PAGE0001") as PageId,
          filters_from: ["time", "scope"],
        };
    }
  }

  function buildMeasure(): {
    readonly name: string;
    readonly agg: Aggregation;
    readonly field?: FieldId;
  } {
    const cleanName = measureName().trim().toLowerCase().replace(/[^a-z0-9_]+/g, "_") || "total";
    const field = measureField();
    if (sourceValue() !== "__project__" && field && isFieldId(field)) {
      return { name: cleanName, agg: measureAgg(), field };
    }
    return { name: cleanName, agg: measureAgg() };
  }

  function buildCandidate(): ItemSpec {
    const prim = primitive();
    const base = buildDefaultItemForPrimitive(prim, props.catalog, {
      id: props.mode === "edit" && props.initialItem ? props.initialItem.id : undefined,
      title: title().trim(),
      description: description().trim() || undefined,
      queryKind: queryKind(),
      layout: { w: layoutW(), h: layoutH() },
      pinned: pinned(),
      existingItemIds: props.existingItemIds,
    });

    const ownership =
      props.mode === "edit" && props.initialItem
        ? { ...props.initialItem.ownership, pinned: pinned() }
        : { origin: "user" as const, pinned: pinned(), user_modified: [] as readonly string[] };
    const provenance =
      props.mode === "edit" && props.initialItem?.provenance
        ? props.initialItem.provenance
        : { created_by: "user" as const };

    const link = buildLink();
    const common = {
      spec_version: 1 as const,
      id: base.id,
      title: title().trim(),
      ...(description().trim() ? { description: description().trim() } : {}),
      ...(link ? { link } : {}),
      layout: { w: layoutW(), h: layoutH() },
      ownership,
      provenance,
    };

    const source =
      sourceValue() === "__project__"
        ? ({ scope: "project" } as const)
        : ({ event: sourceValue() as EventTypeId } as const);
    const measure = buildMeasure();
    const timeWithCompare = {
      range: timeRange(),
      ...(comparePrev() ? { compare: "previous_period" as const } : {}),
    };

    switch (prim) {
      case "metric_tile": {
        const kind = queryKind() === "series" ? "series" : "scalar";
        const query =
          kind === "series"
            ? ({
                kind: "series",
                source,
                measures: [measure],
                time: { ...timeWithCompare, interval: "auto" },
              } as Extract<QueryIr, { kind: "series" }>)
            : ({
                kind: "scalar",
                source,
                measures: [measure],
                time: timeWithCompare,
              } as Extract<QueryIr, { kind: "scalar" }>);
        return {
          ...common,
          primitive: "metric_tile",
          query,
          config: {
            format: valueFormat(),
            compare: comparePrev() ? "previous_period" : "none",
            good_direction: goodDirection(),
            sparkline: sparkline() || kind === "series",
          },
        };
      }
      case "timeseries": {
        const gb = groupBy1();
        return {
          ...common,
          primitive: "timeseries",
          query: {
            kind: "series",
            source,
            measures: [measure],
            group_by: gb ? [gb as BuiltinGroupByDimension] : [],
            time: { ...timeWithCompare, interval: "auto" },
          } as Extract<QueryIr, { kind: "series" }>,
          config: {
            style: tsStyle(),
            stack: tsStack(),
            y_format: valueFormat(),
            annotations: tsAnnotations(),
          },
        };
      }
      case "bar": {
        const dim = (groupBy1() || "service") as EventGroupByDimension;
        return {
          ...common,
          primitive: "bar",
          query: {
            kind: "breakdown",
            source,
            measures: [measure],
            group_by: [dim],
            limit: barLimit(),
            other_bucket: barOtherBucket(),
            time: timeWithCompare,
          } as Extract<QueryIr, { kind: "breakdown" }>,
          config: {
            orientation: barOrientation(),
            limit: barLimit(),
            other_bucket: barOtherBucket(),
            format: valueFormat(),
            show_share: barShowShare(),
          },
        };
      }
      case "funnel": {
        const s1 = (funnelStep1() || activeEvents()[0]?.id || "evt_01DEFAULT01") as EventTypeId;
        const s2 = (funnelStep2() || activeEvents()[1]?.id || s1) as EventTypeId;
        const s1Label = props.catalog.events.find((e) => e.id === s1)?.label ?? "Step 1";
        const s2Label = props.catalog.events.find((e) => e.id === s2)?.label ?? "Step 2";
        const evIds = Array.from(new Set([s1, s2]));
        return {
          ...common,
          primitive: "funnel",
          query: {
            kind: "funnel",
            source: evIds.length === 1 ? { event: evIds[0]! } : { events: evIds },
            entity: entityRef(),
            steps: [
              { event: s1, label: s1Label },
              { event: s2, label: s2Label },
            ],
            window: funnelWindow(),
            time: timeWithCompare,
          },
          config: {
            window: funnelWindow(),
          },
        };
      }
      case "retention": {
        const evId = (
          sourceValue() === "__project__" ? activeEvents()[0]?.id ?? "evt_01DEFAULT01" : sourceValue()
        ) as EventTypeId;
        return {
          ...common,
          primitive: "retention",
          query: {
            kind: "retention",
            source: { event: evId },
            entity: entityRef(),
            cohort: { event: evId },
            return: { event: evId },
            period: retentionPeriod(),
            periods: retentionPeriods(),
            time: timeWithCompare,
          },
          config: {
            period: retentionPeriod(),
            periods_shown: retentionPeriods(),
          },
        };
      }
      case "distribution": {
        const evId = (
          sourceValue() === "__project__" ? activeEvents()[0]?.id ?? "evt_01DEFAULT01" : sourceValue()
        ) as EventTypeId;
        const fieldId = (distField() || "fld_01NUMVAL01") as FieldId;
        return {
          ...common,
          primitive: "distribution",
          query: {
            kind: "distribution",
            source: { event: evId },
            field: fieldId,
            buckets: distBuckets(),
            percentiles: ["p50", "p90", "p95", "p99"],
            time: timeWithCompare,
          },
          config: {
            buckets: distBuckets(),
            percentiles: ["p50", "p90", "p95", "p99"],
            scale: distScale(),
            format: valueFormat(),
          },
        };
      }
      case "heatmap": {
        const x = (groupBy1() || "service") as EventGroupByDimension;
        const y = (groupBy2() || "env") as EventGroupByDimension;
        return {
          ...common,
          primitive: "heatmap",
          query: {
            kind: "breakdown",
            source,
            measures: [measure],
            group_by: [x, y],
            time: timeWithCompare,
          } as Extract<QueryIr, { kind: "breakdown" }>,
          config: {
            x,
            y,
            scale: distScale(),
            format: valueFormat(),
          },
        };
      }
      case "table": {
        if (queryKind() === "rows" && sourceValue() !== "__project__") {
          const evId = sourceValue() as EventTypeId;
          const fields = selectableFields().slice(0, 2);
          return {
            ...common,
            primitive: "table",
            query: {
              kind: "rows",
              source: { event: evId },
              fields: ["ts", "service", ...fields.map((f) => f.id)],
              limit: 25,
              time: { range: timeRange() },
            },
            config: {
              columns: [
                { key: "ts", label: "Time" },
                { key: "service", label: "Service" },
                ...fields.map((f) => ({ key: f.id, label: f.label })),
              ],
            },
          };
        }
        const dim = (groupBy1() || "service") as EventGroupByDimension;
        const dimLabel =
          groupDimensionOptions().find((opt) => opt.value === dim)?.label ?? dim;
        return {
          ...common,
          primitive: "table",
          query: {
            kind: "breakdown",
            source,
            measures: [measure],
            group_by: [dim],
            limit: 15,
            time: timeWithCompare,
          } as Extract<QueryIr, { kind: "breakdown" }>,
          config: {
            columns: [
              { key: dim, label: dimLabel },
              { key: measure.name, label: measure.name, format: valueFormat() },
            ],
            sort: { column: measure.name, direction: "desc" },
          },
        };
      }
      case "log_stream":
        return {
          ...common,
          primitive: "log_stream",
          query: {
            kind: "logs",
            source: { scope: "project" },
            ...(logSearchText().trim() ? { text: logSearchText().trim() } : {}),
            limit: 50,
            time: { range: timeRange() },
          },
          config: {
            columns: ["ts", "severity", "service", "body"],
            live: logLive(),
            wrap: logWrap(),
          },
        };
      case "entity_list": {
        const evId = (
          sourceValue() === "__project__" ? activeEvents()[0]?.id ?? "evt_01DEFAULT01" : sourceValue()
        ) as EventTypeId;
        return {
          ...common,
          primitive: "entity_list",
          query: {
            kind: "entities",
            source: { event: evId },
            entity: entityRef(),
            measures: [measure],
            limit: 10,
            time: timeWithCompare,
          },
          config: {
            entity: entityRef(),
            columns: [{ key: measure.name, label: measure.name, format: valueFormat() }],
            row_link: { to: "entity_timeline", entity: entityRef(), filters_from: ["time", "entity"] },
          },
        };
      }
      case "entity_timeline": {
        const timelineQuery: Extract<QueryIr, { kind: "entity_timeline" }> =
          sourceValue() === "__project__"
            ? {
                kind: "entity_timeline",
                source: { scope: "project" },
                entity: entityRef(),
                limit: 25,
                order: "desc",
                time: { range: timeRange() },
              }
            : {
                kind: "entity_timeline",
                source: { event: sourceValue() as EventTypeId },
                entity: entityRef(),
                limit: 25,
                order: "desc",
                time: { range: timeRange() },
              };
        return {
          ...common,
          primitive: "entity_timeline",
          query: timelineQuery,
          config: {
            entity: entityRef(),
            ...(sourceValue() !== "__project__" ? { event_types: [sourceValue() as EventTypeId] } : {}),
          },
        };
      }
      case "alert_list":
        return {
          ...common,
          primitive: "alert_list",
          config: {
            ...(alertRules().length > 0 ? { rules: alertRules() } : {}),
            states: alertStates().length > 0 ? alertStates() : ["firing"],
          },
        };
      case "note": {
        const noteScalar: Extract<QueryIr, { kind: "scalar" }> =
          sourceValue() === "__project__"
            ? {
                kind: "scalar",
                source: { scope: "project" },
                measures: [{ name: "total", agg: "count" }],
                time: { range: timeRange() },
              }
            : {
                kind: "scalar",
                source: { event: sourceValue() as EventTypeId },
                measures: [{ name: "total", agg: "count" }],
                time: { range: timeRange() },
              };
        return {
          ...common,
          primitive: "note",
          config: {
            text: noteText().trim(),
            ...(noteBindScalar()
              ? {
                  bindings: {
                    total: {
                      query: noteScalar,
                      measure: "total",
                      format: "number",
                    },
                  },
                }
              : {}),
          },
        };
      }
    }
  }

  function handleSubmit(event: SubmitEvent) {
    event.preventDefault();
    const candidate = buildCandidate();
    const saved = props.initialItem;
    const preserve = saved && initialValues && saved.primitive === candidate.primitive
      && saved.query?.kind === candidate.query?.kind;
    const validated = validateItemSpec(preserve ? applyFormValues(saved, initialValues, candidate) : candidate, {
      catalog: props.catalog,
      pageIds: pageIds(),
    });
    if (!validated.ok) {
      setIssues(validated.issues);
      return;
    }
    setIssues([]);
    props.onSave(validated.value);
  }

  const showMeasureFields = () => {
    const p = primitive();
    if (p === "table" && queryKind() === "rows") return false;
    return (
      p === "metric_tile" ||
      p === "timeseries" ||
      p === "bar" ||
      p === "heatmap" ||
      p === "table" ||
      p === "entity_list"
    );
  };

  const allowProjectScope = () => {
    const p = primitive();
    if (p === "table" && queryKind() === "rows") return false;
    return (
      p === "metric_tile" ||
      p === "timeseries" ||
      p === "bar" ||
      p === "heatmap" ||
      p === "table" ||
      p === "entity_timeline" ||
      p === "note"
    );
  };

  return (
    <Show when={props.open}>
      <div
        class={styles.dialogBackdrop}
        onClick={(event) => {
          if (event.target === event.currentTarget) props.onCancel();
        }}
      >
        <div
          class={[styles.dialog, styles.dialogWide]}
          role="dialog"
          aria-modal="true"
          aria-labelledby="item-form-title"
        >
          <header class={styles.dialogHeader}>
            <div>
              <h2 id="item-form-title" class={styles.dialogTitle}>
                {props.mode === "edit" ? "Edit item" : `Add item to ${props.sectionTitle}`}
              </h2>
              <p class={styles.dialogSubtitle}>
                Choose one of the 13 closed primitives, bind a validated Query IR, and set 12-column grid dimensions.
              </p>
            </div>
            <Button size="sm" variant="ghost" aria-label="Close item dialog" onClick={props.onCancel}>
              <Icon svg={xIcon} />
            </Button>
          </header>

          <form class={styles.dialogForm} onSubmit={handleSubmit} novalidate>
            <Show when={issues().length > 0}>
              <Notice tone="danger" title="Fix item configuration before saving">
                <ul class={styles.issueList}>
                  <For each={issues()}>
                    {(issue) => (
                      <li>
                        <code>{issue.path}</code>: {issue.message}
                      </li>
                    )}
                  </For>
                </ul>
              </Notice>
            </Show>

            <div class={styles.formRow}>
              <div class={styles.formField}>
                <label class={styles.formLabel} for="builder-item-title">
                  Item title
                </label>
                <input
                  ref={titleInput}
                  id="builder-item-title"
                  class={styles.textInput}
                  type="text"
                  placeholder="e.g. Revenue per day"
                  value={title()}
                  onInput={(e) => setTitle(e.currentTarget.value)}
                  required
                />
              </div>

              <div class={styles.formField}>
                <label class={styles.formLabel} for="builder-item-primitive">
                  Primitive
                </label>
                <select
                  id="builder-item-primitive"
                  class={styles.selectInput}
                  value={primitive()}
                  onChange={(e) => handlePrimitiveChange(e.currentTarget.value as DisplayPrimitive)}
                >
                  <For each={DISPLAY_PRIMITIVES}>
                    {(prim) => <option value={prim}>{PRIMITIVE_LABELS[prim]}</option>}
                  </For>
                </select>
              </div>
            </div>

            <div class={styles.formField}>
              <label class={styles.formLabel} for="builder-item-description">
                Description (optional)
              </label>
              <input
                id="builder-item-description"
                class={styles.textInput}
                type="text"
                placeholder="Explain what this item measures or how to interpret it"
                value={description()}
                onInput={(e) => setDescription(e.currentTarget.value)}
              />
            </div>

            <Show when={primitive() !== "alert_list"}>
              <fieldset class={styles.fieldset}>
                <legend class={styles.fieldsetLegend}>
                  {primitive() === "note" ? "Scalar binding query (optional)" : "Query IR"}
                </legend>

                <Show when={allowedKinds().length > 1}>
                  <div class={styles.formField}>
                    <label class={styles.formLabel} for="builder-item-query-kind">
                      Query kind
                    </label>
                    <select
                      id="builder-item-query-kind"
                      class={styles.selectInput}
                      value={queryKind()}
                      onChange={(e) => setQueryKind(e.currentTarget.value as QueryKind)}
                    >
                      <For each={allowedKinds()}>
                        {(kind) => <option value={kind}>{kind}</option>}
                      </For>
                    </select>
                  </div>
                </Show>

                <Show when={primitive() !== "log_stream" && primitive() !== "funnel"}>
                  <div class={styles.formRow}>
                    <div class={styles.formField}>
                      <label class={styles.formLabel} for="builder-item-source">
                        Source
                      </label>
                      <select
                        id="builder-item-source"
                        class={styles.selectInput}
                        value={sourceValue()}
                        onChange={(e) => handleSourceChange(e.currentTarget.value)}
                      >
                        <Show when={allowProjectScope()}>
                          <option value="__project__">Project scope (all records)</option>
                        </Show>
                        <For each={props.catalog.events}>
                          {(ev) => (
                            <option value={ev.id}>
                              {ev.label} ({ev.name}){ev.retired ? " [retired]" : ""}
                            </option>
                          )}
                        </For>
                      </select>
                    </div>

                    <div class={styles.formField}>
                      <label class={styles.formLabel} for="builder-item-range">
                        Default time range
                      </label>
                      <select
                        id="builder-item-range"
                        class={styles.selectInput}
                        value={timeRange()}
                        onChange={(e) => setTimeRange(e.currentTarget.value as RelativeDuration)}
                      >
                        <For each={DEFAULT_TIME_RANGE_PRESETS}>
                          {(preset) => <option value={preset.range}>{preset.label}</option>}
                        </For>
                      </select>
                    </div>
                  </div>
                </Show>

                <Show when={showMeasureFields()}>
                  <div class={styles.formRowThree}>
                    <div class={styles.formField}>
                      <label class={styles.formLabel} for="builder-item-measure-name">
                        Measure name
                      </label>
                      <input
                        id="builder-item-measure-name"
                        class={styles.textInput}
                        type="text"
                        value={measureName()}
                        onInput={(e) => setMeasureName(e.currentTarget.value)}
                      />
                    </div>

                    <div class={styles.formField}>
                      <label class={styles.formLabel} for="builder-item-measure-agg">
                        Aggregation
                      </label>
                      <select
                        id="builder-item-measure-agg"
                        class={styles.selectInput}
                        value={measureAgg()}
                        onChange={(e) => setMeasureAgg(e.currentTarget.value as Aggregation)}
                      >
                        <For each={AGGREGATIONS}>
                          {(agg) => (
                            <option
                              value={agg.value}
                              disabled={
                                sourceValue() === "__project__" &&
                                agg.value !== "count" &&
                                agg.value !== "count_distinct" &&
                                agg.value !== "rate"
                              }
                            >
                              {agg.label}
                            </option>
                          )}
                        </For>
                      </select>
                    </div>

                    <Show when={sourceValue() !== "__project__"}>
                      <div class={styles.formField}>
                        <label class={styles.formLabel} for="builder-item-measure-field">
                          Field {NUMERIC_AGGREGATIONS.has(measureAgg()) ? "(numeric)" : "(optional)"}
                        </label>
                        <select
                          id="builder-item-measure-field"
                          class={styles.selectInput}
                          value={measureField()}
                          onChange={(e) => setMeasureField(e.currentTarget.value)}
                        >
                          <option value="">None (record count)</option>
                          <For each={selectedEvent()?.fields ?? []}>
                            {(f) => (
                              <option value={f.id}>
                                {f.label} ({f.type}){f.retired ? " [retired]" : ""}
                              </option>
                            )}
                          </For>
                        </select>
                      </div>
                    </Show>
                  </div>
                </Show>

                <Show when={primitive() === "bar" || primitive() === "timeseries" || (primitive() === "table" && queryKind() === "breakdown")}>
                  <div class={styles.formField}>
                    <label class={styles.formLabel} for="builder-item-group-by">
                      Group by dimension {primitive() === "timeseries" ? "(optional)" : ""}
                    </label>
                    <select
                      id="builder-item-group-by"
                      class={styles.selectInput}
                      value={groupBy1()}
                      onChange={(e) => setGroupBy1(e.currentTarget.value)}
                    >
                      <Show when={primitive() === "timeseries"}>
                        <option value="">None (single series)</option>
                      </Show>
                      <For each={groupDimensionOptions()}>
                        {(opt) => <option value={opt.value}>{opt.label}</option>}
                      </For>
                    </select>
                  </div>
                </Show>

                <Show when={primitive() === "heatmap"}>
                  <div class={styles.formRow}>
                    <div class={styles.formField}>
                      <label class={styles.formLabel} for="builder-item-heatmap-x">
                        X dimension
                      </label>
                      <select
                        id="builder-item-heatmap-x"
                        class={styles.selectInput}
                        value={groupBy1()}
                        onChange={(e) => setGroupBy1(e.currentTarget.value)}
                      >
                        <For each={groupDimensionOptions()}>
                          {(opt) => <option value={opt.value}>{opt.label}</option>}
                        </For>
                      </select>
                    </div>
                    <div class={styles.formField}>
                      <label class={styles.formLabel} for="builder-item-heatmap-y">
                        Y dimension
                      </label>
                      <select
                        id="builder-item-heatmap-y"
                        class={styles.selectInput}
                        value={groupBy2()}
                        onChange={(e) => setGroupBy2(e.currentTarget.value)}
                      >
                        <For each={groupDimensionOptions()}>
                          {(opt) => <option value={opt.value}>{opt.label}</option>}
                        </For>
                      </select>
                    </div>
                  </div>
                </Show>

                <Show when={primitive() === "funnel"}>
                  <div class={styles.formRowThree}>
                    <div class={styles.formField}>
                      <label class={styles.formLabel} for="builder-funnel-s1">
                        Step 1 event
                      </label>
                      <select
                        id="builder-funnel-s1"
                        class={styles.selectInput}
                        value={funnelStep1()}
                        onChange={(e) => setFunnelStep1(e.currentTarget.value)}
                      >
                        <For each={activeEvents()}>
                          {(ev) => <option value={ev.id}>{ev.label}</option>}
                        </For>
                      </select>
                    </div>
                    <div class={styles.formField}>
                      <label class={styles.formLabel} for="builder-funnel-s2">
                        Step 2 event
                      </label>
                      <select
                        id="builder-funnel-s2"
                        class={styles.selectInput}
                        value={funnelStep2()}
                        onChange={(e) => setFunnelStep2(e.currentTarget.value)}
                      >
                        <For each={activeEvents()}>
                          {(ev) => <option value={ev.id}>{ev.label}</option>}
                        </For>
                      </select>
                    </div>
                    <div class={styles.formField}>
                      <label class={styles.formLabel} for="builder-funnel-window">
                        Conversion window
                      </label>
                      <select
                        id="builder-funnel-window"
                        class={styles.selectInput}
                        value={funnelWindow()}
                        onChange={(e) => setFunnelWindow(e.currentTarget.value as RelativeDuration)}
                      >
                        <option value="15m">15m</option>
                        <option value="1h">1h</option>
                        <option value="24h">24h</option>
                        <option value="7d">7d</option>
                      </select>
                    </div>
                  </div>
                </Show>

                <Show when={primitive() === "retention"}>
                  <div class={styles.formRow}>
                    <div class={styles.formField}>
                      <label class={styles.formLabel} for="builder-retention-period">
                        Cohort period
                      </label>
                      <select
                        id="builder-retention-period"
                        class={styles.selectInput}
                        value={retentionPeriod()}
                        onChange={(e) => setRetentionPeriod(e.currentTarget.value as RetentionPeriod)}
                      >
                        <option value="day">Day</option>
                        <option value="week">Week</option>
                        <option value="month">Month</option>
                      </select>
                    </div>
                    <div class={styles.formField}>
                      <label class={styles.formLabel} for="builder-retention-periods">
                        Periods shown
                      </label>
                      <input
                        id="builder-retention-periods"
                        class={styles.textInput}
                        type="number"
                        min="1"
                        max="52"
                        value={String(retentionPeriods())}
                        onInput={(e) => setRetentionPeriods(Number(e.currentTarget.value) || 1)}
                      />
                    </div>
                  </div>
                </Show>

                <Show when={primitive() === "distribution"}>
                  <div class={styles.formRowThree}>
                    <div class={styles.formField}>
                      <label class={styles.formLabel} for="builder-dist-field">
                        Numeric field
                      </label>
                      <select
                        id="builder-dist-field"
                        class={styles.selectInput}
                        value={distField()}
                        onChange={(e) => setDistField(e.currentTarget.value)}
                      >
                        <For each={selectedEvent()?.fields ?? []}>
                          {(f) => (
                            <option value={f.id}>
                              {f.label} ({f.type}){f.retired ? " [retired]" : ""}
                            </option>
                          )}
                        </For>
                      </select>
                    </div>
                    <div class={styles.formField}>
                      <label class={styles.formLabel} for="builder-dist-buckets">
                        Buckets
                      </label>
                      <input
                        id="builder-dist-buckets"
                        class={styles.textInput}
                        type="number"
                        min="2"
                        max="200"
                        value={String(distBuckets())}
                        onInput={(e) => setDistBuckets(Number(e.currentTarget.value) || 10)}
                      />
                    </div>
                    <div class={styles.formField}>
                      <label class={styles.formLabel} for="builder-dist-scale">
                        Scale
                      </label>
                      <select
                        id="builder-dist-scale"
                        class={styles.selectInput}
                        value={distScale()}
                        onChange={(e) => setDistScale(e.currentTarget.value as ScaleType)}
                      >
                        <option value="linear">Linear</option>
                        <option value="log">Logarithmic</option>
                      </select>
                    </div>
                  </div>
                </Show>

                <Show
                  when={
                    primitive() === "funnel" ||
                    primitive() === "retention" ||
                    primitive() === "entity_list" ||
                    primitive() === "entity_timeline"
                  }
                >
                  <div class={styles.formField}>
                    <label class={styles.formLabel} for="builder-item-entity">
                      Entity
                    </label>
                    <select
                      id="builder-item-entity"
                      class={styles.selectInput}
                      value={entityRef()}
                      onChange={(e) => setEntityRef(e.currentTarget.value as EntityRef)}
                    >
                      <For each={props.catalog.entities}>
                        {(ent) => (
                          <option value={ent.ref}>
                            {ent.label}
                            {ent.retired ? " [retired]" : ""}
                          </option>
                        )}
                      </For>
                    </select>
                  </div>
                </Show>

                <Show when={primitive() === "log_stream"}>
                  <div class={styles.formField}>
                    <label class={styles.formLabel} for="builder-log-search">
                      Log search text (optional)
                    </label>
                    <input
                      id="builder-log-search"
                      class={styles.textInput}
                      type="text"
                      placeholder="Whole-word search text"
                      value={logSearchText()}
                      onInput={(e) => setLogSearchText(e.currentTarget.value)}
                    />
                  </div>
                </Show>
              </fieldset>
            </Show>

            <fieldset class={styles.fieldset}>
              <legend class={styles.fieldsetLegend}>Display configuration</legend>

              <Show when={primitive() === "metric_tile"}>
                <div class={styles.formRowThree}>
                  <div class={styles.formField}>
                    <label class={styles.formLabel} for="builder-metric-format">
                      Number format
                    </label>
                    <select
                      id="builder-metric-format"
                      class={styles.selectInput}
                      value={valueFormat()}
                      onChange={(e) => setValueFormat(e.currentTarget.value as NumberFormat)}
                    >
                      <For each={NUMBER_FORMATS}>
                        {(fmt) => <option value={fmt.value}>{fmt.label}</option>}
                      </For>
                    </select>
                  </div>
                  <div class={styles.formField}>
                    <label class={styles.formLabel} for="builder-metric-direction">
                      Good direction
                    </label>
                    <select
                      id="builder-metric-direction"
                      class={styles.selectInput}
                      value={goodDirection()}
                      onChange={(e) => setGoodDirection(e.currentTarget.value as GoodDirection)}
                    >
                      <option value="up">Higher is better</option>
                      <option value="down">Lower is better</option>
                      <option value="neutral">Neutral</option>
                    </select>
                  </div>
                  <label class={styles.checkboxRow}>
                    <input
                      type="checkbox"
                      checked={comparePrev()}
                      onChange={(e) => setComparePrev(e.currentTarget.checked)}
                    />
                    <span>Compare previous period</span>
                  </label>
                </div>
              </Show>

              <Show when={primitive() === "timeseries"}>
                <div class={styles.formRow}>
                  <div class={styles.formField}>
                    <label class={styles.formLabel} for="builder-ts-style">
                      Series style
                    </label>
                    <select
                      id="builder-ts-style"
                      class={styles.selectInput}
                      value={tsStyle()}
                      onChange={(e) => setTsStyle(e.currentTarget.value as TimeseriesStyleConfig)}
                    >
                      <option value="line">Line</option>
                      <option value="area">Area</option>
                      <option value="bar">Bar</option>
                    </select>
                  </div>
                  <div class={styles.formField}>
                    <label class={styles.formLabel} for="builder-ts-format">
                      Y-axis format
                    </label>
                    <select
                      id="builder-ts-format"
                      class={styles.selectInput}
                      value={valueFormat()}
                      onChange={(e) => setValueFormat(e.currentTarget.value as NumberFormat)}
                    >
                      <For each={NUMBER_FORMATS}>
                        {(fmt) => <option value={fmt.value}>{fmt.label}</option>}
                      </For>
                    </select>
                  </div>
                </div>
                <label class={styles.checkboxRow}>
                  <input
                    type="checkbox"
                    checked={tsStack()}
                    onChange={(e) => setTsStack(e.currentTarget.checked)}
                  />
                  <span>Stack series</span>
                </label>
                <div class={styles.formField}>
                  <span class={styles.formLabel}>Annotations</span>
                  <div class={styles.checkboxGrid}>
                    <For each={ANNOTATION_SOURCES}>
                      {(src) => (
                        <label class={styles.checkboxRow}>
                          <input
                            type="checkbox"
                            checked={tsAnnotations().includes(src)}
                            onChange={() => toggleAnnotation(src)}
                          />
                          <span>{ANNOTATION_SOURCE_LABELS[src]}</span>
                        </label>
                      )}
                    </For>
                  </div>
                </div>
              </Show>

              <Show when={primitive() === "bar"}>
                <div class={styles.formRowThree}>
                  <div class={styles.formField}>
                    <label class={styles.formLabel} for="builder-bar-orientation">
                      Orientation
                    </label>
                    <select
                      id="builder-bar-orientation"
                      class={styles.selectInput}
                      value={barOrientation()}
                      onChange={(e) => setBarOrientation(e.currentTarget.value as BarOrientation)}
                    >
                      <option value="horizontal">Horizontal</option>
                      <option value="vertical">Vertical</option>
                    </select>
                  </div>
                  <div class={styles.formField}>
                    <label class={styles.formLabel} for="builder-bar-limit">
                      Top N limit
                    </label>
                    <input
                      id="builder-bar-limit"
                      class={styles.textInput}
                      type="number"
                      min="1"
                      max="50"
                      value={String(barLimit())}
                      onInput={(e) => setBarLimit(Number(e.currentTarget.value) || 8)}
                    />
                  </div>
                  <div class={styles.formField}>
                    <label class={styles.formLabel} for="builder-bar-format">
                      Value format
                    </label>
                    <select
                      id="builder-bar-format"
                      class={styles.selectInput}
                      value={valueFormat()}
                      onChange={(e) => setValueFormat(e.currentTarget.value as NumberFormat)}
                    >
                      <For each={NUMBER_FORMATS}>
                        {(fmt) => <option value={fmt.value}>{fmt.label}</option>}
                      </For>
                    </select>
                  </div>
                </div>
                <div class={styles.checkboxGrid}>
                  <label class={styles.checkboxRow}>
                    <input
                      type="checkbox"
                      checked={barOtherBucket()}
                      onChange={(e) => setBarOtherBucket(e.currentTarget.checked)}
                    />
                    <span>Include "Other" bucket</span>
                  </label>
                  <label class={styles.checkboxRow}>
                    <input
                      type="checkbox"
                      checked={barShowShare()}
                      onChange={(e) => setBarShowShare(e.currentTarget.checked)}
                    />
                    <span>Show percentage share</span>
                  </label>
                </div>
              </Show>

              <Show when={primitive() === "log_stream"}>
                <div class={styles.checkboxGrid}>
                  <label class={styles.checkboxRow}>
                    <input
                      type="checkbox"
                      checked={logLive()}
                      onChange={(e) => setLogLive(e.currentTarget.checked)}
                    />
                    <span>Live tail mode</span>
                  </label>
                  <label class={styles.checkboxRow}>
                    <input
                      type="checkbox"
                      checked={logWrap()}
                      onChange={(e) => setLogWrap(e.currentTarget.checked)}
                    />
                    <span>Wrap long log lines</span>
                  </label>
                </div>
              </Show>

              <Show when={primitive() === "alert_list"}>
                <div class={styles.formField}>
                  <span class={styles.formLabel}>Alert rules</span>
                  <div class={styles.checkboxGrid}>
                    <For each={props.catalog.alertRules}>
                      {(rule) => (
                        <label class={styles.checkboxRow}>
                          <input
                            type="checkbox"
                            checked={alertRules().includes(rule.id)}
                            onChange={() => toggleAlertRule(rule.id)}
                          />
                          <span>
                            {rule.name}
                            {rule.retired ? " [retired]" : ""}
                          </span>
                        </label>
                      )}
                    </For>
                  </div>
                </div>
                <div class={styles.formField}>
                  <span class={styles.formLabel}>Incident states</span>
                  <div class={styles.checkboxGrid}>
                    <For each={ALERT_STATE_OPTIONS}>
                      {(st) => (
                        <label class={styles.checkboxRow}>
                          <input
                            type="checkbox"
                            checked={alertStates().includes(st)}
                            onChange={() => toggleAlertState(st)}
                          />
                          <span>{st}</span>
                        </label>
                      )}
                    </For>
                  </div>
                </div>
              </Show>

              <Show when={primitive() === "note"}>
                <div class={styles.formField}>
                  <label class={styles.formLabel} for="builder-note-text">
                    Note text (no literal numbers; use {"{{total}}"} for bound scalar values)
                  </label>
                  <textarea
                    id="builder-note-text"
                    class={styles.textArea}
                    rows="3"
                    value={noteText()}
                    onInput={(e) => setNoteText(e.currentTarget.value)}
                  />
                </div>
                <label class={styles.checkboxRow}>
                  <input
                    type="checkbox"
                    checked={noteBindScalar()}
                    onChange={(e) => setNoteBindScalar(e.currentTarget.checked)}
                  />
                  <span>Bind {"{{total}}"} to a live scalar count query</span>
                </label>
              </Show>

              <Show
                when={
                  primitive() === "distribution" ||
                  primitive() === "heatmap" ||
                  primitive() === "table" ||
                  primitive() === "entity_list"
                }
              >
                <div class={styles.formField}>
                  <label class={styles.formLabel} for="builder-generic-format">
                    Value format
                  </label>
                  <select
                    id="builder-generic-format"
                    class={styles.selectInput}
                    value={valueFormat()}
                    onChange={(e) => setValueFormat(e.currentTarget.value as NumberFormat)}
                  >
                    <For each={NUMBER_FORMATS}>
                      {(fmt) => <option value={fmt.value}>{fmt.label}</option>}
                    </For>
                  </select>
                </div>
              </Show>

              <div class={styles.formRow}>
                <div class={styles.formField}>
                  <label class={styles.formLabel} for="builder-item-link">
                    Drill-down link (optional)
                  </label>
                  <select
                    id="builder-item-link"
                    class={styles.selectInput}
                    value={linkMode()}
                    onChange={(e) => setLinkMode(e.currentTarget.value as LinkMode)}
                  >
                    <option value="none">None</option>
                    <option value="logs">Filtered log stream</option>
                    <option value="entity_timeline">Entity timeline</option>
                    <Show when={props.pages.length > 0}>
                      <option value="page">Dashboard page</option>
                    </Show>
                  </select>
                </div>

                <Show when={linkMode() === "page"}>
                  <div class={styles.formField}>
                    <label class={styles.formLabel} for="builder-item-link-page">
                      Target page
                    </label>
                    <select
                      id="builder-item-link-page"
                      class={styles.selectInput}
                      value={linkPageId()}
                      onChange={(e) => setLinkPageId(e.currentTarget.value)}
                    >
                      <For each={props.pages}>
                        {(pg) => <option value={pg.id}>{pg.title}</option>}
                      </For>
                    </select>
                  </div>
                </Show>
              </div>
            </fieldset>

            <fieldset class={styles.fieldset}>
              <legend class={styles.fieldsetLegend}>12-column grid layout &amp; ownership</legend>
              <div class={styles.formRow}>
                <div class={styles.formField}>
                  <label class={styles.formLabel} for="builder-item-w">
                    Width (1–12 columns)
                  </label>
                  <input
                    id="builder-item-w"
                    class={styles.textInput}
                    type="number"
                    min={String(MIN_LAYOUT_W)}
                    max={String(MAX_LAYOUT_W)}
                    value={String(layoutW())}
                    onInput={(e) => setLayoutW(Number(e.currentTarget.value))}
                  />
                </div>
                <div class={styles.formField}>
                  <label class={styles.formLabel} for="builder-item-h">
                    Height (1–24 rows)
                  </label>
                  <input
                    id="builder-item-h"
                    class={styles.textInput}
                    type="number"
                    min={String(MIN_LAYOUT_H)}
                    max={String(MAX_LAYOUT_H)}
                    value={String(layoutH())}
                    onInput={(e) => setLayoutH(Number(e.currentTarget.value))}
                  />
                </div>
              </div>
              <label class={styles.checkboxRow}>
                <input
                  type="checkbox"
                  checked={pinned()}
                  onChange={(e) => setPinned(e.currentTarget.checked)}
                />
                <span>Pin this item (prevents agent runs from modifying or retiring it)</span>
              </label>
            </fieldset>

            <footer class={styles.dialogFooter}>
              <Button variant="secondary" onClick={props.onCancel}>
                Cancel
              </Button>
              <Button variant="primary" type="submit">
                {props.mode === "edit" ? "Update item" : "Add item"}
              </Button>
            </footer>
          </form>
        </div>
      </div>
    </Show>
  );
}
