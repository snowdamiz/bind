from AcceptedPatchWire import apply_dashboard_suggestion
from DashboardAdmission import ExecutionHealth
from DashboardPatches import PatchSuggestion, ProposedPatch, SuggestionReason, compile_dashboard_suggestion
from DashboardRetirement import FieldStatus, RetirementEvidence
from DashboardRuns import DashboardChangeBudget
from Fixture import blank, check, copy, evidence, fixture_candidate, layout, run_fixture, snapshot, unwrap
from PatchEvidence import CurrentAdmission, PatchBase
from PatchSnapshot import children, id_of, put_member, refs, same_value, sections, value_text
from PatchTypes import CandidateOption, ItemRef, PageIcon, PageRef, PatchOperation, PatchRetirementReason, SectionRef, SizePreset, TextTarget, TimeRange, PlannerControl
from RankIdentity import key_string
from RankingQuery import read_query_value
from RecordJson import JsonValue, encode_json_value, parse_json_value

fn bundle(ops :: List<PatchOperation>) -> PatchSuggestion do
  PatchSuggestion { reason: SuggestionReason.Autonomy, patches: List.map(List.enumerate(ops),
    fn((index, operation)) -> ProposedPatch { index: index, operation: operation } end) }
end

fn rejected<T>(value :: T!String, message :: String) -> Unit do
  case value do Err(_) -> (); Ok(_) -> panic(message) end
end

pub fn accepted_cases() do
  let (first, first_proof) = fixture_candidate(70, false)
  let (second, second_proof) = fixture_candidate(71, false)
  let (third, third_proof) = fixture_candidate(72, false)
  let (fourth, fourth_proof) = fixture_candidate(73, false)
  let admitted = evidence([first_proof, second_proof, third_proof, fourth_proof])
  let page_a = PageRef.AddedPage("p1")
  let page_b = PageRef.AddedPage("p2")
  let source = SectionRef.AddedSection("s1")
  let destination = SectionRef.AddedSection("s2")
  let initial = run_fixture(blank(), DashboardChangeBudget.AddAndEdit(2, 2, 0, 0), admitted,
    [PatchOperation.AddPage(page_a, "Source", PageIcon.Overview, None),
      PatchOperation.AddSection(page_a, source, "First", None),
      PatchOperation.AddItem(source, first, copy("First item"), SizePreset.Wide),
      PatchOperation.AddPage(page_b, "Destination", PageIcon.Overview, None),
      PatchOperation.AddSection(page_b, destination, "Second", None),
      PatchOperation.AddItem(destination, second, copy("Second item"), SizePreset.Medium)])
  let original = layout(initial.snapshot)
  let left = List.head(original.pages)
  let right = List.last(original.pages)
  let source_section = List.head(sections(left))
  let into = List.head(sections(right))
  let moving = List.head(original.items)
  let other = List.last(original.items)
  let id = id_of(moving)
  let item_ref = ItemRef.CurrentItem(id)
  let other_ref = ItemRef.CurrentItem(id_of(other))
  let pinned = put_member(read_query_value(moving, "ownership"), "pinned", JsonBool(true))
  let owner = put_member(pinned, "user_modified", JsonArray([JsonString("description")]))
  let owned = put_member(moving, "ownership", owner)
  let bar = put_member(read_query_value(right, "filter_bar"), "collapsed", JsonBool(true))
  let preserved_right = put_member(right, "filter_bar", bar)
  let base = PatchBase { project_id: 1, run: "018f1234-1234-7123-9123-123456789abc", revision: Some("3"),
    snapshot: snapshot([left, preserved_right], [owned, other]) }
  let option = CandidateOption.RangeChoice(TimeRange.Days7)
  let row = CurrentAdmission { item: id, query: first_proof.query, fields: first_proof.fields,
    group_fields: first_proof.group_fields, options: [option] }
  let scoped = %{admitted | current: [row]}
  let rename = PatchOperation.SetText(TextTarget.ItemCopy(item_ref), copy("Approved title"))
  let range = PatchOperation.SetOption(item_ref, option)
  let move = PatchOperation.MoveItem(item_ref, SectionRef.CurrentSection(id_of(into)), Some(other_ref))
  let filters = PatchOperation.SetFilterBar(PageRef.CurrentPage(id_of(right)), [PlannerControl.FieldFilter("fld_Region")])
  let declined = run_fixture(base, DashboardChangeBudget.AddAndEdit(0, 0, 0, 0), scoped, [rename, range, move])
  check(declined.snapshot == base.snapshot && List.length(declined.suggestions) == 3, "automatic policy refuses the pinned edits and move")
  let deferred = List.head(declined.suggestions)
  let offered = unwrap(compile_dashboard_suggestion(base, deferred, scoped))
  let approval = unwrap(apply_dashboard_suggestion(base, offered.patch))
  check(value_text(List.head(layout(approval.snapshot).items), "title") == "Approved title",
    "a real deferred patch compiles and applies to its pinned target")
  let proposal = bundle([rename, range, move, filters])
  let offer = unwrap(compile_dashboard_suggestion(base, proposal, scoped))
  let approval = unwrap(apply_dashboard_suggestion(base, offer.patch))
  let updated = layout(approval.snapshot)
  let result = List.head(updated.items)
  let result_owner = read_query_value(result, "ownership")
  check(same_value(read_query_value(result_owner, "pinned"), JsonBool(true)), "acceptance preserves pin state")
  check(same_value_list(children(result_owner, "user_modified"), ["description", "title", "query.time", "placement"]),
    "acceptance adds precise ownership paths and preserves prior user edits")
  check(same_value(read_query_value(owned, "layout"), read_query_value(result, "layout"))
    && same_value(read_query_value(owned, "provenance"), read_query_value(result, "provenance"))
    && same_value(other, List.last(updated.items)), "accepted move and settings preserve layout, provenance and unrelated items")
  let current_time = read_query_value(read_query_value(result, "query"), "time")
  check(value_text(current_time, "range") == "7d" && value_text(current_time, "interval") == "1d",
    "accepted option changes the offered range only")
  check(refs(List.head(sections(List.head(updated.pages)))) == []
    && id_of(List.head(sections(List.head(updated.pages)))) == id_of(source_section)
    && refs(List.head(sections(List.last(updated.pages)))) == [id_of(other), id],
    "accepted move inserts after the exact anchor and preserves the empty source section")
  let filter_bar = read_query_value(List.last(updated.pages), "filter_bar")
  check(value_text(List.head(children(filter_bar, "controls")), "field") == "fld_Region"
    && same_value(read_query_value(filter_bar, "collapsed"), JsonBool(true)), "accepted filter keeps unrelated bar fields")
  let again = unwrap(compile_dashboard_suggestion(base, proposal, scoped))
  let read_base = %{base | run: "run_" <> base.run}
  let replay = unwrap(apply_dashboard_suggestion(read_base, again.patch))
  check(Json.encode(offer.patch) == Json.encode(again.patch) && approval.changes == replay.changes
    && approval.snapshot == replay.snapshot, "accepted patch and snapshot are deterministic")
  check(!String.contains(Json.encode(offer.patch), "Shows observed events.") && !String.contains(Json.encode(offer.patch), "evt_Metric71"),
    "delta does not serialize untouched item data or existing provenance")
  let wire = unwrap(parse_json_value(Json.encode(offer.patch)))
  check(List.length(children(wire, "ops")) == 4 && value_text(List.head(children(wire, "ops")), "rename_to") == "Approved title",
    "ops contain generic changes and the exact accepted rename suppression key")
  let changed_wire = put_member(wire, "ops", JsonArray(List.reverse(children(wire, "ops"))))
  rejected(apply_dashboard_suggestion(base, unwrap(Json.parse(unwrap(encode_json_value(changed_wire))))), "changed stored metadata must fail")
  rejected(apply_dashboard_suggestion(%{base | project_id: 2}, offer.patch), "foreign project must fail")
  rejected(apply_dashboard_suggestion(%{base | run: "run_Foreign"}, offer.patch), "foreign run must fail")
  rejected(apply_dashboard_suggestion(%{base | revision: Some("4")}, offer.patch), "foreign revision must fail")
  rejected(apply_dashboard_suggestion(%{base | snapshot: initial.snapshot}, offer.patch), "same revision with changed content must fail")
  let semantic = %{base | snapshot: String.replace(base.snapshot, "\"order\":0", "\"order\":0.00")}
  let numeric_replay = unwrap(apply_dashboard_suggestion(semantic, offer.patch))
  check(numeric_replay.changes == approval.changes, "JSONB numeric spelling does not change the base identity")
  rejected(compile_dashboard_suggestion(base, bundle([rename, range]), %{scoped | current: [%{row | query: second_proof.query}]}),
    "a stale option proof rejects the entire bundle")
  let field = CandidateOption.BreakdownField("fld_Unknown")
  let unbound = %{row | options: [field]}
  rejected(compile_dashboard_suggestion(base, bundle([PatchOperation.SetOption(item_ref, field)]), %{scoped | current: [unbound]}),
    "a nominal option cannot authorize an unadmitted field")
  rejected(compile_dashboard_suggestion(base, bundle([move, filters]), %{scoped | current: []}),
    "a filter without current field evidence must fail")
  rejected(compile_dashboard_suggestion(base, bundle([PatchOperation.MoveItem(item_ref, SectionRef.CurrentSection(id_of(into)), Some(item_ref))]), scoped),
    "an invalid move anchor must fail")
  rejected(compile_dashboard_suggestion(base,
    bundle([PatchOperation.AddItem(SectionRef.CurrentSection(id_of(into)), second, copy("Duplicate"), SizePreset.Medium)]), scoped),
    "acceptance does not bypass duplicate identity")
  println("PASS accepted pinned text, option and cross-page move, controls, exact base and rejected evidence/collisions")
  let repair_proof = RetirementEvidence { created_at: scoped.now - 40 * 86400, no_data_days: 0,
    item_views_30d: 0, page_views_30d: 0, fields: FieldStatus.RetiredFieldWithRepair }
  let repair_evidence = %{scoped | retirements: Map.put(Map.new(), id, repair_proof)}
  let repair = PatchOperation.ReplaceItem(item_ref, third, copy("Repaired item"))
  let replacement = unwrap(compile_dashboard_suggestion(base, bundle([repair]), repair_evidence))
  let repaired = List.head(layout(unwrap(apply_dashboard_suggestion(base, replacement.patch)).snapshot).items)
  check(same_value(read_query_value(owned, "provenance"), read_query_value(repaired, "provenance"))
    && same_value(read_query_value(owned, "description"), read_query_value(repaired, "description"))
    && same_value(read_query_value(owned, "layout"), read_query_value(repaired, "layout"))
    && replacement.candidate_keys == [third_proof.key],
    "accepted repair preserves provenance, description and layout and records the incoming candidate separately")
  rejected(compile_dashboard_suggestion(base, bundle([repair]), scoped), "a repair requires retirement evidence")
  let retired = PatchOperation.RetireItem(item_ref, PatchRetirementReason.BrokenReference)
  rejected(compile_dashboard_suggestion(base, bundle([retired]), scoped), "retirement also requires evidence")
  let broken = %{repair_proof | fields: FieldStatus.RetiredFieldWithoutRepair}
  let retirement = %{scoped | retirements: Map.put(Map.new(), id, broken)}
  let retired_offer = unwrap(compile_dashboard_suggestion(base, bundle([retired]), retirement))
  let retire_result = unwrap(apply_dashboard_suggestion(base, retired_offer.patch))
  let retire_layout = layout(retire_result.snapshot)
  check(List.length(retire_layout.items) == 1 && List.length(retire_layout.pages) == 2
    && refs(List.head(sections(List.head(retire_layout.pages)))) == []
    && String.contains(retire_result.changes, "event_count"), "accepted retirement keeps the old headings and its archetype signal")
  let middle = PageRef.AddedPage("p3")
  let inserted = PageRef.AddedPage("p4")
  let middle_section = SectionRef.AddedSection("s3")
  let inserted_section = SectionRef.AddedSection("s4")
  let inserts = [PatchOperation.AddPage(middle, "Middle", PageIcon.Overview, Some(PageRef.CurrentPage(id_of(left)))),
    PatchOperation.AddPage(inserted, "Inserted", PageIcon.Overview, Some(middle)),
    PatchOperation.AddSection(inserted, middle_section, "Anchor", None),
    PatchOperation.AddSection(inserted, inserted_section, "New section", Some(middle_section)),
    PatchOperation.AddItem(inserted_section, fourth, copy("New item"), SizePreset.Medium)]
  let refused = run_fixture(base, DashboardChangeBudget.AddAndEdit(2, 2, 0, 0), scoped, inserts)
  let deferred = List.head(refused.suggestions)
  check(refused.snapshot == base.snapshot && List.length(deferred.patches) == 5, "deferred offer retains transitive page and section anchors")
  let insert = unwrap(compile_dashboard_suggestion(base, deferred, scoped))
  let applied = unwrap(apply_dashboard_suggestion(base, insert.patch))
  let with_insert = layout(applied.snapshot)
  check(List.map(with_insert.pages, fn page -> value_text(page, "title") end) == ["Source", "Middle", "Inserted", "Destination"]
    && same_value(read_query_value(List.last(with_insert.pages), "order"), JsonNumber("3")),
    "editor can accept a dense ordered insertion while preserving old relative order")
  check(List.map(sections(List.get(with_insert.pages, 2)), fn section -> value_text(section, "title") end) == ["Anchor", "New section"]
    && String.contains(applied.changes, key_string(fourth_proof.key)), "ordered dependencies survive and record exact candidate identity")
  rejected(compile_dashboard_suggestion(%{base | revision: Some("4"), snapshot: applied.snapshot}, deferred, scoped),
    "a resolved stable page ID already on the base must fail")
  let unhealthy = [first_proof, second_proof, third_proof, %{fourth_proof | health: ExecutionHealth.Unhealthy}]
  rejected(compile_dashboard_suggestion(base, deferred, %{scoped | candidates: unhealthy}),
    "unhealthy candidate evidence rejects the whole dependent bundle")
  println("PASS accepted repair preserves provenance and ordered insertion retains transitive prerequisites")
end

fn same_value_list(values :: List<JsonValue>, texts :: List<String>) -> Bool do
  same_value(JsonArray(values), JsonArray(List.map(texts, fn text -> JsonString(text) end)))
end
