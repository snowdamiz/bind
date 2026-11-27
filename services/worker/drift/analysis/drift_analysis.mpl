from DriftSites import IndexedCallSite, IndexedHole, literals
from DriftPairing import FilePairs

pub type FindingKind do
  CallsiteAdded
  Reworded
  FieldAdded
  FieldChanged
  FieldRemoved
  CallsiteRemoved
  SeverityChanged
  BecameDynamic
  PiiAdded
end deriving(Eq, Debug)

pub type FindingLevel do
  Info
  Warning
  Breaking
end deriving(Eq, Debug)

pub struct FieldReference do
  field_id :: String
  referenced :: Bool
end

pub struct RegistryImpact do
  template_id :: U64
  event_type_id :: String
  last_template :: Bool
  event_referenced :: Bool
  severity_alert :: Bool
  fields :: Map<Int, FieldReference>
end

pub struct FieldReplacement do
  base_site_id :: U64
  head_site_id :: U64
  base_hole :: Int
  head_hole :: Int
end

pub struct ReferenceFacts do
  base_registry :: Map<U64, RegistryImpact>
  field_replacements :: List<FieldReplacement>
  head_pii :: Map<U64, Map<Int, String>>
end

pub struct RegistryTarget do
  template_id :: U64
  event_type_id :: String
  field_id :: Option<String>
end

pub struct Finding do
  kind :: FindingKind
  level :: FindingLevel
  base_site_id :: Option<U64>
  head_site_id :: Option<U64>
  base_hole :: Option<Int>
  head_hole :: Option<Int>
  registry :: Option<RegistryTarget>
  pii_class :: Option<String>
end

struct Context do
  base_site_id :: Option<U64>
  head_site_id :: Option<U64>
  registry :: Option<RegistryImpact>
  pii :: Map<Int, String>
end

type HolePair do
  Both(IndexedHole, IndexedHole)
  BaseHole(IndexedHole)
  HeadHole(IndexedHole)
end

struct HoleMatches do
  remaining_head :: List<IndexedHole>
  paired :: List<HolePair>
  remaining_base :: List<IndexedHole>
end

pub fn finding_kind_name(kind :: FindingKind) -> String do
  case kind do
    CallsiteAdded -> "callsite_added"
    Reworded -> "reworded"
    FieldAdded -> "field_added"
    FieldChanged -> "field_changed"
    FieldRemoved -> "field_removed"
    CallsiteRemoved -> "callsite_removed"
    SeverityChanged -> "severity_changed"
    BecameDynamic -> "became_dynamic"
    PiiAdded -> "pii_added"
  end
end

pub fn finding_level_name(level :: FindingLevel) -> String do
  case level do
    Info -> "info"
    Warning -> "warning"
    Breaking -> "breaking"
  end
end

pub fn empty_reference_facts() -> ReferenceFacts do
  ReferenceFacts { base_registry: Map.new(), field_replacements: [], head_pii: Map.new() }
end

fn field_reference(registry :: Option<RegistryImpact>,
  hole :: Option<Int>) -> Option<FieldReference> do
  case (registry, hole) do
    (Some(impact), Some(n)) when Map.has_key(impact.fields, n) -> Some(Map.get(impact.fields, n))
    _ -> None
  end
end

fn finding(context :: Context,
  kind :: FindingKind,
  level :: FindingLevel,
  base_hole :: Option<Int>,
  head_hole :: Option<Int>,
  pii_class :: Option<String>) -> Finding do
  let registry = Option.map(context.registry,
    fn(impact) do
      let field = field_reference(context.registry, base_hole)
      RegistryTarget {
        template_id: impact.template_id,
        event_type_id: impact.event_type_id,
        field_id: Option.map(field, fn item -> item.field_id end)
      }
    end)
  Finding {
    kind: kind,
    level: level,
    base_site_id: context.base_site_id,
    head_site_id: context.head_site_id,
    base_hole: base_hole,
    head_hole: head_hole,
    registry: registry,
    pii_class: pii_class
  }
end

fn pii_findings(context :: Context, head_hole :: Int) -> List<Finding> do
  if Map.has_key(context.pii, head_hole) do
    let class = Map.get(context.pii, head_hole)
    [finding(context, PiiAdded, Warning, None, Some(head_hole), Some(class))]
  else
    []
  end
end

fn take_holes(base :: List<IndexedHole>,
  initial :: HoleMatches,
  matches :: Fun(IndexedHole, IndexedHole) -> Bool) -> HoleMatches do
  List.reduce(base,
    initial,
    fn(state, left) do
      case List.find(state.remaining_head, fn right -> matches(left, right) end) do
        Some(right) ->
          %{state |
            remaining_head: List.filter(state.remaining_head, fn hole -> hole.n != right.n end),
            paired: [Both(left, right)] ++ state.paired
          }
        None ->
          %{state | remaining_base: [left] ++ state.remaining_base}
      end
    end)
end

fn pair_holes(base :: List<IndexedHole>, head :: List<IndexedHole>) -> List<HolePair> do
  let same_shape = take_holes(List.sort(base, fn a, b -> a.n - b.n end),
    HoleMatches {
      remaining_head: List.sort(head, fn a, b -> a.n - b.n end),
      paired: [],
      remaining_base: []
    },
    fn a, b -> a.expr == b.expr && a.type_hint == b.type_hint end)
  let same_expression = take_holes(List.reverse(same_shape.remaining_base),
    %{same_shape | remaining_base: []},
    fn a, b -> a.expr == b.expr end)
  let same_ordinal = take_holes(List.reverse(same_expression.remaining_base),
    %{same_expression | remaining_base: []},
    fn a, b -> a.n == b.n end)
  List.reverse(same_ordinal.paired)
    ++ List.map(List.reverse(same_ordinal.remaining_base), fn hole -> BaseHole(hole) end)
    ++ List.map(same_ordinal.remaining_head, fn hole -> HeadHole(hole) end)
end

fn referenced(context :: Context, hole :: Int) -> Bool do
  case field_reference(context.registry, Some(hole)) do
    Some(field) -> field.referenced
    None -> false
  end
end

fn replaced(context :: Context,
  replacements :: List<FieldReplacement>,
  base :: Int,
  head :: Int) -> Bool do
  referenced(context, base)
    && List.any(replacements,
      fn replacement -> Some(replacement.base_site_id) == context.base_site_id
        && Some(replacement.head_site_id) == context.head_site_id
        && replacement.base_hole == base
        && replacement.head_hole == head end)
end

fn hole_findings(pair :: HolePair,
  context :: Context,
  replacements :: List<FieldReplacement>) -> List<Finding> do
  case pair do
    Both(base, head) ->
      if base.expr == head.expr && base.type_hint == head.type_hint do
        return []
      end
      let level = if replaced(context, replacements, base.n, head.n) do
        Breaking
      else
        Info
      end
      let change = finding(context, FieldChanged, level, Some(base.n), Some(head.n), None)
      if base.expr != head.expr do
        [change] ++ pii_findings(context, head.n)
      else
        [change]
      end
    BaseHole(base) ->
      let level = if referenced(context, base.n) do
        Breaking
      else
        Warning
      end
      [finding(context, FieldRemoved, level, Some(base.n), None, None)]
    HeadHole(head) ->
      [finding(context, FieldAdded, Info, None, Some(head.n), None)]
        ++ pii_findings(context, head.n)
  end
end

fn same_expressions(pairs :: List<HolePair>) -> Bool do
  List.all(pairs,
    fn pair -> case pair do
      Both(base, head) -> base.expr == head.expr
      _ -> false
    end end)
end

fn matched_findings(base :: IndexedCallSite,
  head :: IndexedCallSite,
  context :: Context,
  replacements :: List<FieldReplacement>) -> List<Finding> do
  let before = literals(base)
  let head_literals = literals(head)
  let holes = pair_holes(base.holes, head.holes)
  let wording = if before != head_literals
    && List.length(head_literals) > 0
    && same_expressions(holes) do
    [finding(context, Reworded, Info, None, None, None)]
  else
    []
  end
  let severity = case (base.level, head.level) do
    (Some(left), Some(right)) when left != right ->
      let level = case context.registry do
        Some(impact) when impact.severity_alert -> Warning
        _ -> Info
      end
      [finding(context, SeverityChanged, level, None, None, None)]
    _ -> []
  end
  let dynamic = if List.length(before) > 0 && List.length(head_literals) == 0 do
    [finding(context, BecameDynamic, Warning, None, None, None)]
  else
    []
  end
  wording
    ++ List.flat_map(holes, fn pair -> hole_findings(pair, context, replacements) end)
    ++ severity
    ++ dynamic
end

fn facts_for(facts :: ReferenceFacts, base :: Option<U64>, head :: Option<U64>) -> Context do
  let registry = case base do
    Some(id) when Map.has_key(facts.base_registry, id) -> Some(Map.get(facts.base_registry, id))
    _ -> None
  end
  let pii = case head do
    Some(id) when Map.has_key(facts.head_pii, id) -> Map.get(facts.head_pii, id)
    _ -> Map.new()
  end
  Context { base_site_id: base, head_site_id: head, registry: registry, pii: pii }
end

# Facts are scoped to these two snapshots of one mapped service/file.
pub fn classify_file(pairs :: FilePairs, facts :: ReferenceFacts) -> List<Finding> do
  List.flat_map(pairs.sites,
    fn(pair) do
      case pair do
        Paired(base, head, _) ->
          let context = facts_for(facts, Some(base.site_id), Some(head.site_id))
          matched_findings(base, head, context, facts.field_replacements)
        OnlyBase(base) ->
          let context = facts_for(facts, Some(base.site_id), None)
          let level = case context.registry do
            Some(impact) when impact.last_template && impact.event_referenced -> Breaking
            _ -> Info
          end
          let removed = finding(context, CallsiteRemoved, level, None, None, None)
          List.append([], removed)
        OnlyHead(head) ->
          let context = facts_for(facts, None, Some(head.site_id))
          let holes = List.sort(head.holes, fn a, b -> a.n - b.n end)
          let added = finding(context, CallsiteAdded, Info, None, None, None)
          List.append([], added)
            ++ List.flat_map(holes, fn hole -> pii_findings(context, hole.n) end)
      end
    end)
end
