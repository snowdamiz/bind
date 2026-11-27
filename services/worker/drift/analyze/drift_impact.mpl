from DriftAnalysis import (
  FieldReference,
  Finding,
  RegistryImpact,
  classify_file,
  empty_reference_facts
)
from DriftPairing import FilePairs, SitePair
from DriftPinnedIndex import DriftEvidenceStop, DriftFilePin
from DriftReferences import DriftReferences, ReferenceUsers, read_drift_references
from DriftReports import ReportFinding
from DriftSites import IndexedCallSite, IndexedHole

pub struct DriftBaseSitePin do
  file :: DriftFilePin
  blob_sha :: String
  service_id :: String
  site_id :: U64
end deriving(Eq)

pub struct DriftRegistryProjection do
  site :: DriftBaseSitePin
  template_id :: U64
  event_type_id :: String
  fields_by_hole :: Map<Int, String>
  last_template :: Option<Bool>
  protected_event :: Option<Bool>
end

## Resolve only confirmed registry assignments for the exact base site.
## None leaves impact unknown. An error stops publication for retry.
pub type DriftRegistryLookup = Fun(DriftBaseSitePin) -> Option<DriftRegistryProjection>!String

fn present<T>(value :: Option<T>) -> List<T> do
  case value do
    Some(item) -> [item]
    None -> []
  end
end

struct ResolvedImpact do
  registry :: RegistryImpact
  live :: DriftReferences
end

fn has_users(users :: ReferenceUsers) -> Bool do
  List.length(users.item_ids) > 0 || List.length(users.alert_rule_ids) > 0
end

fn resolve_impact(pool :: PoolHandle,
  site :: DriftBaseSitePin,
  hole_numbers :: Set<Int>,
  lookup :: DriftRegistryLookup) -> Result<Option<ResolvedImpact>, DriftEvidenceStop> do
  let projection = case Result.map_err(lookup(site),
    fn _ -> DriftEvidenceError("drift registry lookup failed") end)? do
    None -> return Ok(None)
    Some(value) -> value
  end
  let entries = Map.to_list(projection.fields_by_hole)
  if projection.site != site
    || U64.to_string(projection.template_id) == "0"
    || List.any(entries, fn((hole, _)) -> !Set.contains(hole_numbers, hole) end) do
    return Err(DriftEvidenceError("drift registry projection does not match the base site"))
  end
  let field_ids = List.map(entries, fn((_, id)) -> id end)
    |> Set.from_list()
    |> Set.to_list()
  let file = site.file
  let live = Result.map_err(read_drift_references(pool,
      file.org_id,
      file.project_id,
      projection.event_type_id,
      field_ids),
    fn _ -> DriftEvidenceError("live drift references unavailable") end)?
  if live.deletion_epoch != file.deletion_epoch do
    return Err(DriftAuthorityUnavailable)
  end
  let users_by_field = Map.from_list(List.map(live.fields,
    fn field -> (field.field_id, field.users) end))
  let fields = for (hole, id) in entries do
    if !Map.has_key(users_by_field, id) do
      return Err(DriftEvidenceError("drift reference result omitted a projected field"))
    end
    (hole, FieldReference { field_id: id, referenced: has_users(Map.get(users_by_field, id)) })
  end
  Ok(Some(ResolvedImpact {
    registry: RegistryImpact {
      template_id: projection.template_id,
      event_type_id: projection.event_type_id,
      last_template: projection.last_template == Some(true),
      event_referenced: projection.protected_event == Some(true) || has_users(live.event),
      severity_alert: live.alert_filters_event_on_severity,
      fields: Map.from_list(fields)
    },
    live: live
  }))
end

fn affected(finding :: Finding, impacts :: Map<U64, ResolvedImpact>) -> Option<ReferenceUsers> do
  case (finding.base_site_id, finding.registry) do
    (Some(site), Some(target)) when Map.has_key(impacts, site) ->
      let live = Map.get(impacts, site).live
      case target.field_id do
        Some(field) -> Option.map(List.find(live.fields, fn entry -> entry.field_id == field end),
          fn entry -> entry.users end)
        None when finding.base_hole == None && finding.head_hole == None -> Some(live.event)
        None -> None
      end
    _ -> None
  end
end

pub fn classify_drift_impact(pool :: PoolHandle,
  pairs :: FilePairs,
  base :: Option<(DriftFilePin, String)>,
  service_id :: String,
  lookup :: DriftRegistryLookup) -> Result<List<ReportFinding>, DriftEvidenceStop> do
  let initial = empty_reference_facts()
  let structural = classify_file(pairs, initial)
  let changed_ids = structural
    |> List.flat_map(fn finding -> present(finding.base_site_id) end)
    |> Set.from_list()
  let impacts = case base do
    None -> Map.new()
    Some((file, blob_sha)) ->
      let base_sites :: List<IndexedCallSite> = List.flat_map(pairs.sites,
        fn pair -> case pair do
          Paired(site, _, _) | OnlyBase(site) -> [site]
          OnlyHead(_) -> []
        end end)
      let found = for site in base_sites when Set.contains(changed_ids, site.site_id) do
        let pin = DriftBaseSitePin {
          file: file,
          blob_sha: blob_sha,
          service_id: service_id,
          site_id: site.site_id
        }
        let holes = Set.from_list(List.map(site.holes, fn hole -> hole.n end))
        Option.map(resolve_impact(pool, pin, holes, lookup)?, fn value -> (site.site_id, value) end)
      end
      Map.from_list(List.flat_map(found, present))
  end
  let findings = if Map.size(impacts) == 0 do
    structural
  else
    let registry = Map.from_list(List.map(Map.to_list(impacts),
      fn((id, impact)) -> (id, impact.registry) end))
    classify_file(pairs, %{initial | base_registry: registry})
  end
  Ok(List.map(findings,
    fn finding -> ReportFinding { finding: finding, affected: affected(finding, impacts) } end))
end
