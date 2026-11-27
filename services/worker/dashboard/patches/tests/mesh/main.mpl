from AcceptedCases import accepted_cases
from AcceptedPatchWire import apply_dashboard_suggestion
from RankingQuery import read_query_value
from DashboardAdmission import ExecutionHealth
from DashboardPatches import DropReason, PatchAssembly, PatchDrop, PatchSuggestion, SuggestionReason, assemble_dashboard_patches, compile_dashboard_suggestion
from DashboardRetirement import FieldStatus, RetirementEvidence
from DashboardRuns import DashboardChangeBudget
from Fixture import blank, fixture_candidate, check, copy, evidence, layout, run_fixture, snapshot, unwrap
from PatchEvidence import CurrentAdmission, PatchBase, PatchEvidence
from PatchSnapshot import id_of, put_member, refs, same_value, sections, value_text
from PatchTypes import (
  CandidateOption, ChartStyle, DroppedOperation, GroupOption, GroupSwitch, ItemRef, PageIcon, PageRef,
  PatchOperation, PatchRetirementReason, PlannerControl, PlannerResponse, ScalarBinding, SectionRef, SizePreset, TextTarget
)
from RecordJson import JsonValue, parse_json_value

fn large_plan() do
  let rows = for i in 0..31 do fixture_candidate(i, false) end
  let ops = List.flatten(for page_num in 0..5 do
    let page = PageRef.AddedPage("p#{page_num}")
    let section = SectionRef.AddedSection("s#{page_num}")
    let heading = [PatchOperation.AddPage(page, "Overview", PageIcon.Overview, None),
      PatchOperation.AddSection(page, section, "Overview", None)]
    heading ++ (for index in 0..6 do
      let (choice, _) = List.get(rows, page_num * 6 + index)
      PatchOperation.AddItem(section, choice, copy("Event counts"), SizePreset.Medium)
    end)
  end)
  let admitted = evidence(List.map(rows, fn((_, row)) -> row end))
  let base = blank()
  let published = run_fixture(base, DashboardChangeBudget.AddAndEdit(24, 4, 0, 0), admitted, ops)
  let live = layout(published.snapshot)
  check(List.length(live.pages) == 4 && List.length(live.items) == 24, "blank publication must cap at 24 items and four pages")
  check(List.length(published.changes) == 32, "only applied headings and items enter the changelog")
  check(List.length(published.suggestions) == 6 && List.length(published.dropped) == 2,
    "budget suggestions retain their orphaned page and section prerequisites")
  check(List.all(published.suggestions, fn value -> List.length(value.patches) == 3 end), "suggestion is a complete subtree")
  let repeated = run_fixture(base, DashboardChangeBudget.AddAndEdit(24, 4, 0, 0), admitted, ops)
  check(repeated.snapshot == published.snapshot, "first publication is deterministic")
  let other = run_fixture(%{base | project_id: 2}, DashboardChangeBudget.AddAndEdit(24, 4, 0, 0), admitted, ops)
  check(id_of(List.head(layout(other.snapshot).pages)) != id_of(List.head(live.pages)), "local refs are project scoped")
  let active_ops = List.take(ops, 32)
  for i in 0..10 do
    let retry = %{base | revision: Some("1"), run: "run_Repeat#{i}", snapshot: published.snapshot}
    let replayed = run_fixture(retry, DashboardChangeBudget.AddAndEdit(24, 4, 0, 0), admitted, active_ops)
    check(replayed.snapshot == published.snapshot && List.length(replayed.changes) == 0
      && List.length(replayed.suggestions) == 0, "identical plans against the live revision add nothing")
  end
  let suggestion = run_fixture(base, DashboardChangeBudget.Suggestions, admitted, ops)
  check(suggestion.snapshot == base.snapshot && List.length(suggestion.changes) == 0
    && List.length(suggestion.suggestions) == 1 && List.length(List.head(suggestion.suggestions).patches) == 32,
    "suggest-only keeps the full blank layout together and leaves the head byte-for-byte intact")
  let stored = unwrap(compile_dashboard_suggestion(base, List.head(suggestion.suggestions), admitted))
  let approved = unwrap(apply_dashboard_suggestion(base, stored.patch))
  check(List.length(stored.candidate_keys) == 24
    && same_value(unwrap(parse_json_value(approved.snapshot)), unwrap(parse_json_value(published.snapshot))),
    "accepting the suggest-only bundle reproduces the complete blank layout")
  println("PASS 24 items on four pages, dependency bundles, scoped IDs, ten replays and blank suggest-only acceptance")
end

fn controls_and_notes() do
  let (chart, chart_evidence) = fixture_candidate(40, false)
  let (scalar, scalar_evidence) = fixture_candidate(41, true)
  let page = PageRef.AddedPage("p1")
  let section = SectionRef.AddedSection("s1")
  let switch = GroupSwitch { allowed: [GroupOption { value: "fld_Region", label: "Region" }],
    default_field: Some("fld_Region"), target_items: [] }
  let filter = PatchOperation.SetFilterBar(page, [PlannerControl.FieldFilter("fld_Region"), PlannerControl.SwitchGroup(switch)])
  let binding = ScalarBinding { candidate: scalar, name: "count", measure: "count" }
  let ops = [PatchOperation.AddPage(page, "Overview", PageIcon.Overview, None),
    PatchOperation.AddSection(page, section, "Traffic", None), filter,
    PatchOperation.AddItem(section, chart, copy("Volume"), SizePreset.Wide),
    PatchOperation.AddNote(section, "Received {{count}} events.", [binding]),
    PatchOperation.AddNote(section, "Summary", [])]
  let budget = DashboardChangeBudget.AddAndEdit(4, 1, 0, 0)
  let accepted = run_fixture(blank(), budget, evidence([chart_evidence, scalar_evidence]), ops)
  check(List.length(accepted.changes) == 5 && List.length(accepted.dropped) == 1, "admitted controls and a scalar note apply")
  let live = layout(accepted.snapshot)
  check(List.length(live.items) == 2, "one note and one query item survive")
  let rejected = run_fixture(blank(), budget,
    evidence([%{chart_evidence | health: ExecutionHealth.Unhealthy}, scalar_evidence]), ops)
  check(List.length(rejected.changes) == 3, "note remains while unhealthy chart and dependent filter drop")
  check(List.any(rejected.dropped, fn row -> case row.reason do
    DropReason.InvalidControls(_) -> row.index == 2
    _ -> false
  end end), "control is revalidated against surviving items")
  let uuid = %{blank() | run: "run_018f1234-1234-7123-9123-123456789abc"}
  let stored_run = run_fixture(uuid, budget, evidence([chart_evidence, scalar_evidence]), ops)
  let first_item = List.head(layout(stored_run.snapshot).items)
  check(value_text(read_query_value(first_item, "provenance"), "run") == "run_018f1234123471239123123456789abc",
    "stored run UUID maps to the ItemSpec provenance ID")
  let stale = run_fixture(blank(), budget, evidence([%{chart_evidence | query: scalar_evidence.query}]), List.take(ops, 5))
  check(stale.snapshot == blank().snapshot && List.length(stale.changes) == 0, "stale health evidence leaves no orphan headings")
  let suggested = run_fixture(blank(), DashboardChangeBudget.Suggestions, evidence([chart_evidence, scalar_evidence]), ops)
  let approved = unwrap(compile_dashboard_suggestion(blank(), List.head(suggested.suggestions), evidence([chart_evidence, scalar_evidence])))
  let accepted = unwrap(apply_dashboard_suggestion(blank(), approved.patch))
  check(List.length(layout(accepted.snapshot).items) == 2 && String.contains(accepted.changes, "add_note"),
    "acceptance revalidates the scalar note and applies controls after the admitted items")
  println("PASS admitted field and group controls, accepted scalar note, exact query evidence and orphan cleanup")
end

fn count_reason(result :: PatchAssembly, reason :: SuggestionReason) -> Int do
  List.length(List.filter(result.suggestions, fn suggestion -> suggestion.reason == reason end))
end

fn ownership_repairs_and_retirement() do
  let (first, first_admission) = fixture_candidate(51, false)
  let (second, second_admission) = fixture_candidate(52, false)
  let (repair, repair_admission) = fixture_candidate(53, false)
  let page = PageRef.AddedPage("p1")
  let section = SectionRef.AddedSection("s1")
  let other = SectionRef.AddedSection("s2")
  let admitted = evidence([first_admission, second_admission, repair_admission])
  let initial = run_fixture(blank(), DashboardChangeBudget.AddAndEdit(5, 1, 0, 0), admitted,
    [PatchOperation.AddPage(page, "Live", PageIcon.Overview, None),
      PatchOperation.AddSection(page, section, "Original", None),
      PatchOperation.AddSection(page, other, "Other", Some(section)),
      PatchOperation.AddItem(section, first, copy("Original chart"), SizePreset.Wide),
      PatchOperation.AddItem(other, second, copy("Pinned chart"), SizePreset.Small)])
  let live = layout(initial.snapshot)
  let original_page = List.head(live.pages)
  let source = List.head(sections(original_page))
  let destination = List.get(sections(original_page), 1)
  let target = List.head(live.items)
  let other_item = List.get(live.items, 1)
  let target_id = id_of(target)
  let target_ref = ItemRef.CurrentItem(target_id)
  let other_ref = ItemRef.CurrentItem(id_of(other_item))
  let add_path = "sections." <> id_of(source) <> ".items." <> target_id <> ".query"
  let protected_page = put_member(original_page, "ownership", JsonValue.JsonObject([
    ("origin", JsonValue.JsonString("agent")), ("pinned", JsonValue.JsonBool(false)),
    ("user_modified", JsonValue.JsonArray([JsonValue.JsonString(add_path)]))]))
  let target_owner = put_member(read_query_value(target, "ownership"), "user_modified", JsonValue.JsonArray([JsonValue.JsonString("description")]))
  let modified_target = put_member(target, "ownership", target_owner)
  let pinned_item = put_member(other_item, "ownership", put_member(read_query_value(other_item, "ownership"), "pinned", JsonValue.JsonBool(true)))
  let base = PatchBase { project_id: 1, run: "run_Existing", revision: Some("1"),
    snapshot: snapshot([protected_page], [modified_target, pinned_item]) }
  let option = CandidateOption.StyleChoice(ChartStyle.Area)
  let current = CurrentAdmission { item: target_id, query: first_admission.query, fields: first_admission.fields,
    group_fields: first_admission.group_fields, options: [option] }
  let ops = [PatchOperation.SetText(TextTarget.ItemCopy(target_ref), copy("Allowed title")),
    PatchOperation.SetText(TextTarget.ItemCopy(other_ref), copy("Denied title")),
    PatchOperation.SetOption(target_ref, option),
    PatchOperation.MoveItem(target_ref, SectionRef.CurrentSection(id_of(destination)), Some(other_ref))]
  let edits = run_fixture(base, DashboardChangeBudget.AddAndEdit(0, 0, 0, 1), %{admitted | current: [current]}, ops)
  let edited = layout(edits.snapshot)
  check(List.length(edits.changes) == 1 && count_reason(edits, SuggestionReason.ProtectedPath) == 2
    && count_reason(edits, SuggestionReason.MoveRequiresAcceptance) == 0
    && count_reason(edits, SuggestionReason.ExistingOptionNeedsAcceptance) == 1, "rename budget, pin and move suggestions")
  check(value_text(List.head(edited.items), "title") == "Allowed title" && same_value(List.get(edited.items, 1), pinned_item),
    "an unrelated protected path leaves the editable title available")
  let source_after = List.head(sections(List.head(edited.pages)))
  check(refs(source) == refs(source_after) && same_value(read_query_value(target, "layout"), read_query_value(List.head(edited.items), "layout")),
    "move does not change placement or dimensions")
  let proof = RetirementEvidence { created_at: admitted.now - 40 * 86_400,
    no_data_days: 0, item_views_30d: 0, page_views_30d: 0, fields: FieldStatus.RetiredFieldWithRepair }
  let repair_ops = [PatchOperation.ReplaceItem(target_ref, repair, copy("Repaired chart"))]
  let repair_evidence = %{admitted | retirements: Map.put(Map.new(), target_id, proof)}
  let repair_budget = DashboardChangeBudget.RepairOnly([target_id])
  let locked_repair = run_fixture(base, repair_budget, repair_evidence, repair_ops)
  check(count_reason(locked_repair, SuggestionReason.ProtectedPath) == 1 && locked_repair.snapshot == base.snapshot,
    "ancestor page query path protects a descendant repair")
  let open_base = %{base | snapshot: initial.snapshot}
  let move = run_fixture(open_base, repair_budget, repair_evidence, [List.get(ops, 3)])
  check(count_reason(move, SuggestionReason.MoveRequiresAcceptance) == 1 && move.snapshot == open_base.snapshot,
    "unprotected move still requires acceptance")
  let fixed = run_fixture(open_base, repair_budget, repair_evidence, repair_ops)
  let fixed_target = List.head(layout(fixed.snapshot).items)
  check(List.length(fixed.changes) == 1 && id_of(fixed_target) == target_id
    && same_value(read_query_value(target, "layout"), read_query_value(fixed_target, "layout")), "repair preserves identity and layout")
  let broken = %{proof | fields: FieldStatus.RetiredFieldWithoutRepair}
  let retire_evidence = %{admitted | retirements: Map.put(Map.new(), target_id, broken)}
  let retired = run_fixture(open_base, repair_budget, retire_evidence, [PatchOperation.RetireItem(target_ref, PatchRetirementReason.BrokenReference)])
  let remaining = layout(retired.snapshot)
  check(List.length(retired.changes) == 1 && List.length(remaining.items) == 1
    && List.length(sections(List.head(remaining.pages))) == 1, "retiring last section item cleans the empty section")
  let suppressed = run_fixture(open_base, DashboardChangeBudget.AddAndEdit(0, 0, 0, 1),
    %{admitted | suppressed_renames: [(target_id, "Allowed title")]}, List.take(ops, 1))
  check(suppressed.snapshot == open_base.snapshot && List.length(suppressed.changes) == 0, "reverted rename is suppressed")
  println("PASS ownership, inherited protected paths, move suggestions, replacement, retirement and suppressed rename")
end

fn deferred_existing_layout() do
  let (first, first_admission) = fixture_candidate(61, false)
  let (second, second_admission) = fixture_candidate(62, false)
  let (extra, extra_admission) = fixture_candidate(63, false)
  let left = PageRef.AddedPage("left")
  let right = PageRef.AddedPage("right")
  let left_section = SectionRef.AddedSection("section_left")
  let right_section = SectionRef.AddedSection("section_right")
  let ops = [PatchOperation.AddPage(left, "Left", PageIcon.Overview, None),
    PatchOperation.AddSection(left, left_section, "Traffic", None),
    PatchOperation.AddItem(left_section, first, copy("Events"), SizePreset.Medium),
    PatchOperation.AddPage(right, "Right", PageIcon.Overview, None),
    PatchOperation.AddSection(right, right_section, "Traffic", None),
    PatchOperation.AddItem(right_section, second, copy("Events"), SizePreset.Medium),
    PatchOperation.AddItem(right_section, extra, copy("Extra"), SizePreset.Medium)]
  let admitted = evidence([first_admission, second_admission, extra_admission])
  let budget = DashboardChangeBudget.AddAndEdit(2, 2, 0, 0)
  let built = run_fixture(blank(), budget, admitted, ops)
  let proposal = List.head(List.head(built.suggestions).patches)
  case proposal.operation do
    PatchOperation.AddItem(SectionRef.CurrentSection(id), _, _, _) ->
      let right_page = List.get(layout(built.snapshot).pages, 1)
      check(id == id_of(List.head(sections(right_page))) && List.length(List.head(built.suggestions).patches) == 1,
        "deferred addition points to the newly published section")
    _ -> panic("budget suggestion must target the now-live section")
  end
  let base = %{blank() | snapshot: built.snapshot, revision: Some("1"), run: "run_Anchor"}
  let rebased = %{base | run: blank().run}
  let offer = unwrap(compile_dashboard_suggestion(rebased, List.head(built.suggestions), admitted))
  let accepted = unwrap(apply_dashboard_suggestion(rebased, offer.patch))
  check(List.length(layout(accepted.snapshot).items) == 3 && List.length(offer.candidate_keys) == 1,
    "a mixed-run offer applies to the committed publication revision and retains the existing items")
  let left_id = id_of(List.head(layout(built.snapshot).pages))
  let middle = PageRef.AddedPage("middle")
  let middle_section = SectionRef.AddedSection("section_middle")
  let insert = [PatchOperation.AddPage(middle, "Middle", PageIcon.Overview, Some(PageRef.CurrentPage(left_id))),
    PatchOperation.AddSection(middle, middle_section, "Traffic", None),
    PatchOperation.AddItem(middle_section, extra, copy("Extra"), SizePreset.Medium)]
  let deferred = run_fixture(base, budget, admitted, insert)
  check(deferred.snapshot == base.snapshot && count_reason(deferred, SuggestionReason.PageOrderNeedsAcceptance) == 1
    && List.length(List.head(deferred.suggestions).patches) == 3, "a middle-page insertion preserves the live order and original subtree")
  println("PASS accepted-ref rebinding and deferred anchored page placement")
end

fn authority_and_indices() do
  let base = blank()
  let plan = PlannerResponse { run: "run_Other", base_revision: None, ops: [], dropped: [] }
  case assemble_dashboard_patches(base, plan, DashboardChangeBudget.Suggestions, evidence([])) do
    Err(_) -> ()
    Ok(_) -> panic("mismatched run must fail")
  end
  let op = PatchOperation.AddPage(PageRef.AddedPage("p1"), "Overview", PageIcon.Overview, None)
  let aligned = %{plan | run: base.run, ops: [op], dropped: [DroppedOperation { index: 0, reason: "bad wire operation" }]}
  let result = unwrap(assemble_dashboard_patches(base, aligned, DashboardChangeBudget.Suggestions, evidence([])))
  check(List.map(result.dropped, fn entry -> entry.index end) == [0, 1], "assembler keeps original wire indices")
  println("PASS run/revision authority and original operation indices")
end

fn main() do
  large_plan()
  controls_and_notes()
  ownership_repairs_and_retirement()
  deferred_existing_layout()
  authority_and_indices()
  accepted_cases()
end
