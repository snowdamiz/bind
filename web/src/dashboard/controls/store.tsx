import {
  createContext,
  createEffect,
  createMemo,
  createSignal,
  onCleanup,
  useContext,
  type Accessor,
} from "solid-js";
import type { JSX } from "@solidjs/web";
import {
  applyControlsToQuery,
  createInitialControlState,
  deriveEffectiveItemRequests,
  isStateModifiedFromDefaults,
  summarizeActiveFilters,
} from "./apply.ts";
import type {
  BuiltinTextFilterField,
  EventGroupByDimension,
  FieldId,
  QueryIr,
} from "./query-ir.ts";
import {
  withCompare,
  withFieldFilter,
  withGroupBy,
  withoutFieldFilter,
  withoutScopeField,
  withScopeField,
  withTimeSelection,
  withToggledCompare,
  withToggledScopeValue,
} from "./state.ts";
import type {
  ControlSuggestions,
  EffectiveItemRequest,
  FieldFilterSelection,
  FilterBarSpec,
  FilterLabelMap,
  GroupSwitchControlSpec,
  PageControlState,
  PageItemBinding,
  QueryBackedItemSpec,
  TimeSelection,
} from "./types.ts";

export type RegisteredGroupSwitch = {
  readonly key: string;
  readonly spec: GroupSwitchControlSpec;
};

export type PageControlsStore = {
  readonly spec: Accessor<FilterBarSpec>;
  readonly defaults: Accessor<PageControlState>;
  readonly state: Accessor<PageControlState>;
  readonly suggestions: Accessor<ControlSuggestions>;
  readonly isModified: Accessor<boolean>;
  readonly activeFilterSummary: Accessor<string>;
  readonly extraGroupSwitches: Accessor<readonly RegisteredGroupSwitch[]>;
  setTimeSelection: (selection: TimeSelection) => void;
  setCompare: (compare: boolean) => void;
  toggleCompare: () => void;
  setScopeField: (field: BuiltinTextFilterField, values: readonly string[]) => void;
  toggleScopeValue: (field: BuiltinTextFilterField, value: string) => void;
  clearScopeField: (field: BuiltinTextFilterField) => void;
  setFieldFilter: (filter: FieldFilterSelection) => void;
  clearFieldFilter: (field: FieldId) => void;
  setGroupBy: (switchKey: string, dimension: EventGroupByDimension | null) => void;
  registerGroupSwitch: (entry: RegisteredGroupSwitch) => () => void;
  reset: () => void;
  effectiveQueryFor: (item: Accessor<QueryBackedItemSpec>) => Accessor<QueryIr>;
  effectiveRequestsFor: (
    items: Accessor<readonly PageItemBinding[]>,
    labels?: FilterLabelMap,
  ) => Accessor<readonly EffectiveItemRequest[]>;
};

export type CreatePageControlsOptions = {
  readonly spec: FilterBarSpec | Accessor<FilterBarSpec>;
  readonly suggestions?: ControlSuggestions | Accessor<ControlSuggestions>;
  readonly initialState?: PageControlState;
};

export function createPageControls(options: CreatePageControlsOptions): PageControlsStore {
  const spec: Accessor<FilterBarSpec> =
    typeof options.spec === "function" ? options.spec : () => options.spec as FilterBarSpec;
  const suggestions: Accessor<ControlSuggestions> =
    typeof options.suggestions === "function"
      ? options.suggestions
      : () => (options.suggestions as ControlSuggestions | undefined) ?? {};

  const [extraGroupSwitches, setExtraGroupSwitches] = createSignal<readonly RegisteredGroupSwitch[]>([]);

  const defaults = createMemo(() => {
    const base = createInitialControlState(spec());
    const extraDefaults: Record<string, EventGroupByDimension | null> = {};
    for (const entry of extraGroupSwitches()) {
      if (entry.spec.default !== undefined && !Object.hasOwn(base.groupBy, entry.key)) {
        const def = entry.spec.default;
        if (
          (def === null && entry.spec.allow_none) ||
          (def !== null && entry.spec.allowed.some((option) => option.value === def))
        ) {
          extraDefaults[entry.key] = def;
        }
      }
    }
    return Object.keys(extraDefaults).length === 0
      ? base
      : { ...base, groupBy: { ...base.groupBy, ...extraDefaults } };
  });

  const [state, setState] = createSignal<PageControlState>(
    options.initialState ?? createInitialControlState(spec()),
  );

  const isModified = createMemo(() => isStateModifiedFromDefaults(state(), defaults()));
  const activeFilterSummary = createMemo(() => summarizeActiveFilters(state(), { spec: spec() }));

  function setTimeSelection(selection: TimeSelection) {
    setState((prev) => withTimeSelection(prev, selection));
  }

  function setCompare(compare: boolean) {
    setState((prev) => withCompare(prev, compare));
  }

  function toggleCompare() {
    setState((prev) => withToggledCompare(prev));
  }

  function setScopeField(field: BuiltinTextFilterField, values: readonly string[]) {
    setState((prev) => withScopeField(prev, field, values));
  }

  function toggleScopeValue(field: BuiltinTextFilterField, value: string) {
    setState((prev) => withToggledScopeValue(prev, field, value));
  }

  function clearScopeField(field: BuiltinTextFilterField) {
    setState((prev) => withoutScopeField(prev, field));
  }

  function setFieldFilter(filter: FieldFilterSelection) {
    setState((prev) => withFieldFilter(prev, filter));
  }

  function clearFieldFilter(field: FieldId) {
    setState((prev) => withoutFieldFilter(prev, field));
  }

  function setGroupBy(switchKey: string, dimension: EventGroupByDimension | null) {
    setState((prev) => withGroupBy(prev, switchKey, dimension));
  }

  function registerGroupSwitch(entry: RegisteredGroupSwitch): () => void {
    setExtraGroupSwitches((prev) => [...prev.filter((item) => item.key !== entry.key), entry]);
    if (entry.spec.default !== undefined && !Object.hasOwn(state().groupBy, entry.key)) {
      const def = entry.spec.default;
      if (
        (def === null && entry.spec.allow_none) ||
        (def !== null && entry.spec.allowed.some((option) => option.value === def))
      ) {
        setState((prev) => withGroupBy(prev, entry.key, def));
      }
    }
    return () => {
      setExtraGroupSwitches((prev) => prev.filter((item) => item.key !== entry.key));
    };
  }

  function reset() {
    setState(defaults());
  }

  function effectiveQueryFor(item: Accessor<QueryBackedItemSpec>): Accessor<QueryIr> {
    return createMemo(() => {
      const target = item();
      return applyControlsToQuery(target.query, state(), {
        itemId: target.id,
        spec: spec(),
        ...(target.applicableFields ? { applicableFields: target.applicableFields } : {}),
        extraGroupSwitches: extraGroupSwitches(),
      });
    });
  }

  function effectiveRequestsFor(
    items: Accessor<readonly PageItemBinding[]>,
    labels?: FilterLabelMap,
  ): Accessor<readonly EffectiveItemRequest[]> {
    return createMemo(() =>
      deriveEffectiveItemRequests(items(), state(), {
        spec: spec(),
        ...(labels ? { labels } : {}),
        extraGroupSwitches: extraGroupSwitches(),
      }),
    );
  }

  return {
    spec,
    defaults,
    state,
    suggestions,
    isModified,
    activeFilterSummary,
    extraGroupSwitches,
    setTimeSelection,
    setCompare,
    toggleCompare,
    setScopeField,
    toggleScopeValue,
    clearScopeField,
    setFieldFilter,
    clearFieldFilter,
    setGroupBy,
    registerGroupSwitch,
    reset,
    effectiveQueryFor,
    effectiveRequestsFor,
  };
}

export const PageControlsContext = createContext<PageControlsStore>();

export function PageControlsProvider(props: {
  store: PageControlsStore;
  children: JSX.Element;
}) {
  return <PageControlsContext value={props.store}>{props.children}</PageControlsContext>;
}

export function usePageControls(): PageControlsStore {
  const store = useContext(PageControlsContext);
  if (!store) {
    throw new Error("usePageControls must be used inside <PageControlsProvider>.");
  }
  return store;
}

export function useOptionalPageControls(): PageControlsStore | undefined {
  return useContext(PageControlsContext);
}

export type QueryExecutionEntry<TResult> =
  | {
      readonly status: "loading";
      readonly request: EffectiveItemRequest;
      readonly runCount: number;
    }
  | {
      readonly status: "ready";
      readonly request: EffectiveItemRequest;
      readonly data: TResult;
      readonly runCount: number;
    }
  | {
      readonly status: "error";
      readonly request: EffectiveItemRequest;
      readonly message: string;
      readonly runCount: number;
    };

export type QueryExecutor<TResult> = (
  request: EffectiveItemRequest,
  signal: AbortSignal,
) => Promise<TResult>;

export type QueryHistoryRecord = {
  readonly sequence: number;
  readonly requestId: string;
  readonly itemId: string;
  readonly bindingKey: string | null;
  readonly primitive: EffectiveItemRequest["primitive"];
  readonly requestKey: string;
  readonly query: QueryIr;
};

/**
 * Coordinates query execution across all query-backed items on a page.
 * Only re-executes an item request when its deterministic `requestKey` changes,
 * aborting superseded in-flight requests automatically.
 */
export function createPageQueryRunner<TResult>(options: {
  readonly requests: Accessor<readonly EffectiveItemRequest[]>;
  readonly execute: QueryExecutor<TResult>;
  readonly trackHistory?: boolean;
}) {
  const [entries, setEntries] = createSignal<Readonly<Record<string, QueryExecutionEntry<TResult>>>>({});
  const [history, setHistory] = createSignal<readonly QueryHistoryRecord[]>([]);
  const activeKeys = new Map<string, string>();
  const controllers = new Map<string, AbortController>();
  const runCounts = new Map<string, number>();
  let queue: { request: EffectiveItemRequest; controller: AbortController; count: number }[] = [];
  let running = 0;
  let closed = false;
  let sequence = 0;

  onCleanup(() => {
    closed = true;
    for (const controller of controllers.values()) {
      controller.abort();
    }
    controllers.clear();
    queue = [];
  });

  function drain() {
    while (!closed && running < 6) {
      const next = queue.shift();
      if (!next) break;
      const { request, controller, count } = next;
      if (controller.signal.aborted) continue;
      running += 1;
      const current = () => !controller.signal.aborted && activeKeys.get(request.requestId) === request.requestKey;

      void Promise.resolve().then(() => {
        controller.signal.throwIfAborted();
        return options.execute(request, controller.signal);
      }).then((data) => {
        if (!current()) return;
        setEntries((prev) => ({
          ...prev,
          [request.requestId]: { status: "ready", request, data, runCount: count },
        }));
      }).catch((error: unknown) => {
        if (!current()) return;
        const message = error instanceof Error ? error.message : "Query execution failed.";
        setEntries((prev) => ({
          ...prev,
          [request.requestId]: { status: "error", request, message, runCount: count },
        }));
      }).finally(() => {
        running -= 1;
        drain();
      });
    }
  }

  createEffect(options.requests, (currentRequests) => {
    const presentIds = new Set(currentRequests.map((req) => req.requestId));

    // Abort and prune requests removed from the page.
    for (const [id, controller] of controllers.entries()) {
      if (!presentIds.has(id)) {
        controller.abort();
        controllers.delete(id);
        activeKeys.delete(id);
      }
    }

    for (const req of currentRequests) {
      if (activeKeys.get(req.requestId) === req.requestKey) {
        continue;
      }

      controllers.get(req.requestId)?.abort();
      const controller = new AbortController();
      controllers.set(req.requestId, controller);
      activeKeys.set(req.requestId, req.requestKey);

      const nextCount = (runCounts.get(req.requestId) ?? 0) + 1;
      runCounts.set(req.requestId, nextCount);
      if (options.trackHistory !== false) {
        sequence += 1;
        const record: QueryHistoryRecord = {
          sequence,
          requestId: req.requestId,
          itemId: req.itemId,
          bindingKey: req.bindingKey,
          primitive: req.primitive,
          requestKey: req.requestKey,
          query: req.query,
        };
        setHistory((prev) => [...prev, record]);
      }
      setEntries((prev) => ({
        ...prev,
        [req.requestId]: {
          status: "loading",
          request: req,
          runCount: nextCount,
        },
      }));

      queue.push({ request: req, controller, count: nextCount });
    }
    drain();
  });

  function entryFor(requestId: string): QueryExecutionEntry<TResult> | undefined {
    return entries()[requestId];
  }

  return {
    entries,
    entryFor,
    history,
  };
}
