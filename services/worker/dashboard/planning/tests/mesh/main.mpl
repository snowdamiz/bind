from ArchetypeInput import ArchetypeInput, AuthorizedEvent, AuthorizedField, FieldKind, FieldSemantic, FieldStats
from Archetypes import generate_candidates
from CandidatePayload import Candidate
from DashboardAdmission import AddRequest, ExecutionHealth, admit_additions, default_budget
from DashboardRanking import RankedCandidate, RankingInput, rank_candidates
from PatchTypes import (
  CandidateOffer, CurrentItemSpec, CurrentPageSpec, CurrentSectionSpec, ItemEvidence, PatchOperation, PatchText,
  PlannerCandidate, PlannerContext, PlannerInput, PlannerResponse, ScopeChoices
)
from PlannerContext import prepare_planner
from PlannerResponse import decode_planner_response
from PlannerSchema import planner_response_schema
from RankIdentity import candidate_key

fn check(condition :: Bool, message :: String) -> Unit do
  if !condition do panic(message) end
end

fn unwrap<T>(value :: T!String) -> T do
  case value do
    Ok(result) -> result
    Err(reason) ->
      panic(reason)
      unwrap(value)
  end
end

fn event(id :: String) -> AuthorizedEvent do
  let stats = Some(FieldStats { null_rate: Some(0.01), distinct_values: Some(8), non_null_values: Some(12_000) })
  let amount = AuthorizedField { id: "fld_money", name: "amount", semantic: FieldSemantic.Money,
    kind: FieldKind.Decimal, unit: Some("usd"), grouping_allowed: false, stats_7d: stats }
  let region = AuthorizedField { id: "fld_region", name: "region", semantic: FieldSemantic.GeoCountry,
    kind: FieldKind.Text, unit: None, grouping_allowed: true, stats_7d: stats }
  AuthorizedEvent { id: id, name: "order paid", severity: None, fields: [amount, region],
    actor_link: None, account_link: None, events_7d: Some(12_000), actor_activity: None }
end

fn rank(events :: List<AuthorizedEvent>) -> List<RankedCandidate> do
  let now = 1_800_000_000
  let candidates = generate_candidates(ArchetypeInput { events: events, actor_history: None,
    error_records: Some(0), release_volume: [] })
  rank_candidates(candidates, RankingInput { now: now, profile: None, events: events,
    last_seen_by_event: Map.from_list(List.map(events, fn event -> (event.id, now - 1) end)),
    project_events_7d: None, project_last_seen: None, usage_by_archetype: Map.new(), suppressions: [], visible: [] })
end

fn planner_input() -> PlannerInput do
  let ranked = rank([event("evt_0001")])
  let offers = for row in ranked when List.contains(["revenue_over_time", "revenue_total"], row.candidate.archetype) do
    let options = if row.candidate.archetype == "revenue_over_time" do
      [BreakdownField("fld_region"), RangeChoice(Days7), RangeChoice(Days30), Comparison(true), StyleChoice(Area)]
    else
      [Comparison(false)]
    end
    CandidateOffer { key: candidate_key(row.candidate), fields: ["fld_money", "fld_region"], options: options }
  end
  let defaults = PatchText { title: "Current item", description: Some("Current description.") }
  let prior = ItemEvidence { groupable: true, fields: ["fld_prior"], options: [RangeChoice(Days90)],
    text_tokens: ["90d"], fallback: defaults }
  let empty = %{prior | groupable: false, fields: [], options: []}
  let first = CurrentSectionSpec { id: "sec_a", items: [
    CurrentItemSpec { id: "itm_chart", note: false, evidence: prior },
    CurrentItemSpec { id: "itm_retire", note: false, evidence: empty },
    CurrentItemSpec { id: "itm_move", note: false, evidence: empty }
  ] }
  let second = CurrentSectionSpec { id: "sec_b", items: [
    CurrentItemSpec { id: "itm_anchor", note: false, evidence: empty },
    CurrentItemSpec { id: "itm_note", note: true, evidence: empty }
  ] }
  let pages = [CurrentPageSpec { id: "pg_a", sections: [first] }, CurrentPageSpec { id: "pg_b", sections: [second] }]
  PlannerInput { run: "run_fixture", base_revision: Some("157"), ranked: ranked, offers: offers, pages: pages,
    scope: ScopeChoices { env: ["production"], services: ["checkout"], release: [] } }
end

fn assigned(ctx :: PlannerContext, name :: String) -> PlannerCandidate do
  case List.find(ctx.candidates, fn row -> row.ranked.candidate.archetype == name end) do
    Some(row) -> row
    None -> panic("expected a ranked archetype in the planner fixture")
  end
end

fn envelope(ops :: List<String>) -> String do
  let body = String.join(ops, ",")
  """{"run":"run_fixture","base_revision":"157","ops":[#{body}]}"""
end

fn decode(ctx :: PlannerContext, ops :: List<String>) -> PlannerResponse do
  unwrap(decode_planner_response(ctx, envelope(ops)))
end

fn op_name(op :: PatchOperation) -> String do
  case op do
    AddPage(_, _, _, _) -> "add_page"
    AddSection(_, _, _, _) -> "add_section"
    AddItem(_, _, _, _) -> "add_item"
    SetText(_, _) -> "set_text"
    SetOption(_, _) -> "set_option"
    ReplaceItem(_, _, _) -> "replace_item"
    MoveItem(_, _, _) -> "move_item"
    RetireItem(_, _) -> "retire_item"
    AddNote(_, _, _) -> "add_note"
    SetFilterBar(_, _) -> "set_filter_bar"
  end
end

fn success(ctx :: PlannerContext, trend :: PlannerCandidate, scalar :: PlannerCandidate) -> Unit do
  let t = trend.id
  let s = scalar.id
  let answer = decode(ctx, [
    """{"op":"add_page","ref":"p8","title":"Revenue","icon":"currency","after":"pg_a"}""",
    """{"op":"add_section","page":"p8","ref":"s32","title":"Overview"}""",
    """{"op":"set_filter_bar","page":"p8","controls":[{"primitive":"field_filter","field":"fld_region"},{"primitive":"time_range","default":"7d","default_compare":false},{"primitive":"scope_filter","default":{"env":"production","service":"checkout"}},{"primitive":"group_switch","allowed":[{"value":"fld_region","label":"Region"}],"default":"fld_region"}]}""",
    """{"op":"add_item","section":"s32","candidate":"#{t}","title":"Revenue over 30d","size":"wide","description":"Measured over 30d."}""",
    """{"op":"set_text","target":"s32","title":"Income"}""",
    """{"op":"set_text","target":"itm_chart","title":"Ninety days","description":"Last 90d."}""",
    """{"op":"set_option","item":"itm_chart","option":"time.range","value":"90d"}""",
    """{"op":"replace_item","item":"itm_chart","candidate":"#{t}","title":"Invented 999","description":"Raised by ٢"}""",
    """{"op":"set_option","item":"itm_chart","option":"chart.style","value":"area"}""",
    """{"op":"set_option","item":"itm_chart","option":"compare","value":true}""",
    """{"op":"set_option","item":"itm_chart","option":"breakdown","value":"fld_region"}""",
    """{"op":"move_item","item":"itm_move","section":"sec_b","after":"itm_anchor"}""",
    """{"op":"retire_item","item":"itm_retire","reason_code":"superseded"}""",
    """{"op":"add_note","section":"s32","text":"Revenue is {{paid}}. [Runbook](/docs/v2)","bindings":{"paid":"#{s}"}}"""
  ])
  if List.length(answer.dropped) != 0 do panic(List.head(answer.dropped).reason) end
  check(List.map(answer.ops, op_name) == ["add_page", "add_section", "set_filter_bar", "add_item", "set_text",
    "set_text", "set_option", "replace_item", "set_option", "set_option", "set_option", "move_item", "retire_item", "add_note"],
    "accepted operation ordering")
  case List.get(answer.ops, 3) do
    AddItem(AddedSection("s32"), selected, copy, Wide) ->
      check(selected.id == t && selected.primitive == "timeseries" && copy.title == "Revenue over 30d", "candidate presentation and copy")
      let request = AddRequest { key: candidate_key(selected.ranked.candidate), primitive: selected.primitive,
        page: "resolved_page", section: "resolved_section", health: ExecutionHealth.Healthy }
      let result = admit_additions(List.map(ctx.candidates, fn row -> row.ranked end), [request], [], [], default_budget(), 1_800_000_000)
      check(List.length(result.additions) == 1, "resolved ranked selection is usable by admission")
    _ -> panic("expected a typed wide addition")
  end
  case List.get(answer.ops, 7) do
    ReplaceItem(CurrentItem("itm_chart"), selected, copy) ->
      check(copy.title == selected.ranked.candidate.title && copy.description == Some(selected.ranked.candidate.reason),
        "unsupported literal numbers fall back to trusted text")
    _ -> panic("expected a typed replacement")
  end
  case List.get(answer.ops, 13) do
    AddNote(AddedSection("s32"), _, [binding]) ->
      check(binding.name == "paid" && binding.candidate.id == s && binding.measure == "revenue", "resolved scalar measure")
    _ -> panic("expected a typed scalar note")
  end
  println("PASS all ten typed operations, preceding refs, scalar resolution, text fallback, and ranked admission handoff")
end

fn check_rejected(ctx :: PlannerContext, raw :: String, label :: String) -> Unit do
  case decode_planner_response(ctx, raw) do
    Err(_) -> ()
    Ok(_) -> panic(label)
  end
end

fn bad_envelopes(ctx :: PlannerContext) -> Unit do
  for raw in [
    """{"run":"wrong","base_revision":"157","ops":[]}""",
    """{"run":"run_fixture","base_revision":"156","ops":[]}""",
    """{"run":"run_fixture","base_revision":157,"ops":[]}""",
    """{"run":"run_fixture","base_revision":null,"ops":[]}""",
    """{"run":"run_fixture","run":"run_fixture","base_revision":"157","ops":[]}""",
    """{"run":"run_fixture","base_revision":"157","ops":[],"tenant":"other"}""",
    """{"run":"run_fixture","ops":[]}""",
    """{"run":"run_fixture","base_revision":"157","ops":{}}""",
    """{"run":"run_fixture","base_revision":"157","ops":[],}""",
    """SELECT * FROM events""",
    """{"run":"run_fixture","base_revision":"157","ops":[]} []"""
  ] do
    check_rejected(ctx, raw, "invalid envelope passed")
  end
  let excessive = for _ in Range.to_list(1..130) do "{}" end
  check_rejected(ctx, envelope(excessive), "operation overflow passed")
  let oversized = String.join(for _ in Range.to_list(1..130) do String.join(for _ in Range.to_list(1..513) do " " end, "") end, "")
  check_rejected(ctx, envelope([]) <> oversized, "byte overflow passed")
  let first = unwrap(prepare_planner(%{planner_input() | pages: [], base_revision: None}))
  let clean = unwrap(decode_planner_response(first,
    """{"run":"run_fixture","base_revision":null,"ops":[{"op":"add_page","ref":"p1","title":"Overview","icon":"overview"}]}"""))
  check(List.length(clean.ops) == 1, "null base works on first run")
  check_rejected(first, envelope([]), "revision crossed blank-slate fence")
  println("PASS exact run and revision fences, first-run null base, closed envelopes, and response bounds")
end

fn bad_ops(ctx :: PlannerContext, trend :: PlannerCandidate, scalar :: PlannerCandidate) -> Unit do
  let t = trend.id
  let s = scalar.id
  let invalid = [
    """{"op":"add_section","page":"p1","ref":"s1","title":"Early"}""",
    """{"op":"add_item","section":"s1","candidate":"#{t}","title":"Early","size":"m"}""",
    """{"op":"add_item","section":"sec_a","candidate":"#{trend.ranked.candidate.key}","title":"Raw key","size":"m"}""",
    """{"op":"add_item","section":"sec_a","candidate":"c41","title":"Too high","size":"m"}""",
    """{"op":"add_item","section":"sec_a","candidate":"c40","title":"Unassigned","size":"m"}""",
    """{"op":"add_item","section":"sec_a","candidate":"#{t}","title":"Bad size","size":"xl"}""",
    """{"op":"add_item","section":"sec_a","candidate":"#{t}","title":"Injection","size":"l","query":{"kind":"logs","tenant":"other"}}""",
    """{"op":"add_item","section":"sec_a","candidate":"#{t}","title":"Injection","size":"l","config":{}}""",
    """{"op":"add_item","section":"sec_a","candidate":"#{t}","title":"Injection","size":"s","provenance":{}}""",
    """{"op":"add_item","section":"sec_a","candidate":"#{t}","title":"Injection","size":"l","sql":"SELECT * FROM logs"}""",
    """{"op":"add_item","section":"sec_a","candidate":{"id":"#{t}","primitive":"table"},"title":"Spec","size":"l"}""",
    """{"op":"add_page","ref":"p1","title":"Unknown icon","icon":"custom"}""",
    """{"op":"add_page","ref":"p0","title":"Invalid reference","icon":"growth"}""",
    """{"op":"add_page","ref":"p1","title":"Forward anchor","icon":"growth","after":"p2"}""",
    """{"op":"add_page","ref":"pg_a","title":"Existing ID","icon":"growth"}""",
    """{"op":"add_section","page":"pg_a","ref":"s1","title":"Other page anchor","after":"sec_b"}""",
    """{"op":"move_item","item":"itm_move","section":"sec_a","after":"itm_anchor"}""",
    """{"op":"move_item","item":"itm_move","section":"sec_a","after":"itm_move"}""",
    """{"op":"set_option","item":"itm_chart","option":"time.range","value":"30d"}""",
    """{"op":"set_option","item":"itm_chart","option":"where.tenant","value":"other"}""",
    """{"op":"set_option","item":"itm_chart","option":"time.range","value":{"range":"90d"}}""",
    """{"op":"retire_item","item":"itm_chart","reason_code":"irrelevant"}""",
    """{"op":"set_text","target":"pg_a","title":"Literal ٣"}""",
    """{"op":"set_text","target":"sec_a","title":"Layout","description":""}""",
    """{"op":"set_text","target":"sec_a","title":"One","\\u0074itle":"Two"}""",
    """{"op":"add_note","section":"sec_a","text":"Bad {{paid}}","bindings":{"paid":"#{t}"}}""",
    """{"op":"add_note","section":"sec_a","text":"Bad {{paid}}","bindings":{"paid":{"query":"SELECT 1"}}}""",
    """{"op":"add_note","section":"sec_a","text":"Bad {{paid}}","bindings":{"paid":"#{s}","paid":"#{s}"}}""",
    """{"op":"add_note","section":"sec_a","text":"Bad {{missing}}","bindings":{"paid":"#{s}"}}""",
    """{"op":"add_note","section":"sec_a","text":"Bad {{ Missing }}"}""",
    """{"op":"add_note","section":"sec_a","text":"Over 4 million"}""",
    """{"op":"add_note","section":"sec_a","text":"[Bad](javascript:alert())"}""",
    """{"op":"add_note","section":"sec_a","text":"[Bad](https://user@example.com/docs)"}""",
    """{"op":"add_note","section":"sec_b","text":"Second note"}""",
    """{"op":"set_filter_bar","page":"pg_b","controls":[{"primitive":"field_filter","field":"fld_prior"}]}""",
    """{"op":"set_filter_bar","page":"pg_a","controls":[{"primitive":"field_filter","field":"fld_prior","default":{"op":"eq","value":"other"}}]}""",
    """{"op":"set_filter_bar","page":"pg_a","controls":[{"primitive":"scope_filter","default":{"tenant":"other"}}]}""",
    """{"op":"set_filter_bar","page":"pg_a","controls":[{"primitive":"scope_filter","default":{"env":"outside"}}]}""",
    """{"op":"set_filter_bar","page":"pg_a","controls":[{"primitive":"scope_filter","default":{"env":"production","env":"production"}}]}""",
    """{"op":"set_filter_bar","page":"pg_a","controls":[{"primitive":"time_range","default":"1d"}]}""",
    """{"op":"set_filter_bar","page":"pg_a","controls":[{"primitive":"time_range","default_compare":"true"}]}""",
    """{"op":"set_filter_bar","page":"pg_a","controls":[{"primitive":"time_range"},{"primitive":"time_range"}]}""",
    """{"op":"set_filter_bar","page":"pg_a","controls":[{"primitive":"group_switch","allowed":[{"value":"fld_region","label":"Region","tenant":"other"}]}]}""",
    """{"op":"set_filter_bar","page":"pg_a","controls":[{"primitive":"group_switch","allowed":[{"value":"fld_region","label":"Region"}],"default":"fld_prior"}]}""",
    """{"op":"set_filter_bar","page":"pg_a","controls":[{"primitive":"arbitrary"}]}""",
    """{"op":"write_sql","sql":"SELECT * FROM logs"}""",
    """{"op":"set_text","op":"move_item","target":"pg_a","title":"Double tag"}"""
  ]
  let answer = decode(ctx, invalid)
  check(List.length(answer.ops) == 0, "unsafe operation reached typed output")
  check(List.map(answer.dropped, fn row -> row.index end) == List.map(List.enumerate(invalid), fn((index, _)) -> index end),
    "every unsafe operation must have an indexed rejection")
  println("PASS duplicate and unknown keys, guessed IDs, injected query/config/tenant authority, notes, and option/control allowlists")
end

fn placement(ctx :: PlannerContext, trend :: PlannerCandidate, scalar :: PlannerCandidate) -> Unit do
  let t = trend.id
  let s = scalar.id
  let answer = decode(ctx, [
    """{"op":"set_filter_bar","page":"pg_a","controls":[{"primitive":"field_filter","field":"fld_prior"}]}""",
    """{"op":"replace_item","item":"itm_chart","candidate":"#{t}","title":"Trend"}""",
    """{"op":"set_filter_bar","page":"pg_b","controls":[{"primitive":"group_switch","allowed":[{"value":"fld_region","label":"Region"}],"target_items":["itm_chart"]}]}""",
    """{"op":"set_filter_bar","page":"pg_a","controls":[{"primitive":"group_switch","allowed":[{"value":"fld_region","label":"Region"}],"target_items":["itm_chart"]}]}""",
    """{"op":"set_option","item":"itm_chart","option":"time.range","value":"90d"}""",
    """{"op":"set_option","item":"itm_chart","option":"compare","value":false}""",
    """{"op":"add_page","ref":"p1","title":"Profit","icon":"currency"}""",
    """{"op":"add_page","ref":"p1","title":"Duplicate","icon":"currency"}""",
    """{"op":"add_section","page":"p1","ref":"s1","title":"Primary"}""",
    """{"op":"add_section","page":"p1","ref":"s1","title":"Duplicate"}""",
    """{"op":"add_section","page":"p1","ref":"s2","title":"Secondary","after":"s1"}""",
    """{"op":"add_note","section":"s1","text":"Revenue is {{paid}}.","bindings":{"paid":"#{s}"}}""",
    """{"op":"add_note","section":"s2","text":"Same page duplicate"}""",
    """{"op":"move_item","item":"itm_note","section":"s2"}""",
    """{"op":"retire_item","item":"itm_move","reason_code":"duplicate"}""",
    """{"op":"move_item","item":"itm_move","section":"sec_b"}""",
    """{"op":"set_filter_bar","page":"pg_b","controls":[{"primitive":"field_filter","field":"fld_region"}]}""" ])
  check(List.map(answer.dropped, fn row -> row.index end) == [0, 2, 4, 5, 7, 9, 12, 13, 15, 16],
    "control page, stale evidence, ref reuse, existing and planned note occupancy, and retire ordering")
  let moved = decode(ctx, [
    """{"op":"set_filter_bar","page":"pg_a","controls":[{"primitive":"field_filter","field":"fld_prior"}]}""",
    """{"op":"move_item","item":"itm_chart","section":"sec_b","after":"itm_anchor"}""",
    """{"op":"set_filter_bar","page":"pg_b","controls":[{"primitive":"field_filter","field":"fld_prior"}]}""" ])
  check(List.map(moved.dropped, fn row -> row.index end) == [0], "final placement controls field visibility")
  let mixed = decode(ctx, [
    """{"op":"add_item","section":"sec_a","candidate":"#{t}","title":"Trend","size":"m"}""",
    """{"op":"set_filter_bar","page":"pg_a","controls":[{"primitive":"group_switch","allowed":[{"value":"fld_region","label":"Region"}]}]}""" ])
  check(List.map(mixed.dropped, fn row -> row.index end) == [1],
    "an untargeted group switch must also be compatible with other groupable items")
  println("PASS final page evidence after move and replace, stale/duplicate anchors, and one note per page")
end

pub fn main() do
  let ctx = unwrap(prepare_planner(planner_input()))
  let trend = assigned(ctx, "revenue_over_time")
  let scalar = assigned(ctx, "revenue_total")
  let wrong_offer = CandidateOffer { key: candidate_key(scalar.ranked.candidate), fields: ["tenant_id"],
    options: [BreakdownField("tenant_id")] }
  case prepare_planner(%{planner_input() | offers: [wrong_offer]}) do
    Err(_) -> ()
    Ok(_) -> panic("non-registry field reached model options")
  end
  success(ctx, trend, scalar)
  bad_envelopes(ctx)
  bad_ops(ctx, trend, scalar)
  placement(ctx, trend, scalar)
  let events = for n in Range.to_list(1..45) do event("evt_#{n}") end
  let cap = unwrap(prepare_planner(%{planner_input() | ranked: rank(events), offers: []}))
  check(List.length(cap.candidates) == 40, "actual ranked shortlist is capped")
  println("SCHEMA " <> Json.encode(unwrap(planner_response_schema(ctx))))
  println("CAP_SCHEMA " <> Json.encode(unwrap(planner_response_schema(cap))))
  let empty = unwrap(prepare_planner(%{planner_input() | ranked: [], offers: [], pages: [], base_revision: None}))
  println("EMPTY_SCHEMA " <> Json.encode(unwrap(planner_response_schema(empty))))
end
