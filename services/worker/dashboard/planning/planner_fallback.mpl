from CandidatePayload import Candidate
from DashboardAdmission import AdmissionBudget
from DashboardRanking import RankedCandidate
from PatchTypes import PlannerCandidate, PlannerContext, PlannerResponse
from PlannerResponse import decode_planner_response

struct FallbackPage do
  title :: String
  icon :: String
  candidates :: List<PlannerCandidate>
  tiles :: Int
end

struct FallbackLayout do
  pages :: List<FallbackPage>
  adds :: Int
end

fn default_page(candidate :: PlannerCandidate) -> (String, String) do
  case candidate.ranked.candidate.page do
    "Revenue" -> ("Revenue", "currency")
    "Growth" -> ("Growth", "growth")
    "Usage" -> ("Usage", "usage")
    "Accounts" -> ("Accounts", "accounts")
    "Reliability" -> ("Reliability", "reliability")
    "Ingestion" -> ("Ingestion", "ingestion")
    _ -> ("Overview", "overview")
  end
end

fn place(layout :: FallbackLayout,
  candidate :: PlannerCandidate,
  budget :: AdmissionBudget) -> FallbackLayout do
  if layout.adds >= budget.adds_this_run do
    return layout
  end
  let (title, icon) = default_page(candidate)
  let tile = if candidate.primitive == "metric_tile" do
    1
  else
    0
  end
  let page = case List.find(layout.pages, fn page -> page.title == title end) do
    Some(page) -> page
    None ->
      if List.length(layout.pages) >= budget.new_pages_this_run do
        return layout
      end
      FallbackPage { title: title, icon: icon, candidates: [], tiles: 0 }
  end
  if List.length(page.candidates) >= budget.items_per_page
    || page.tiles + tile > budget.tiles_per_section do
    return layout
  end
  let updated = %{page | candidates: [candidate] ++ page.candidates, tiles: page.tiles + tile}
  let pages = if List.length(page.candidates) == 0 do
    layout.pages ++ [updated]
  else
    List.map(layout.pages,
      fn current -> if current.title == title do
        updated
      else
        current
      end end)
  end
  %{layout | pages: pages, adds: layout.adds + 1}
end

fn item_op(section :: String, candidate :: PlannerCandidate) -> String do
  let size = if candidate.primitive == "metric_tile" do
    "s"
  else
    "wide"
  end
  Json.encode(json {
    op: "add_item",
    section: section,
    candidate: candidate.id,
    title: candidate.evidence.fallback.title,
    size: size
  })
end

fn layout_ops(ctx :: PlannerContext, budget :: AdmissionBudget) -> List<String> do
  # The snapshot carries refs. Choosing a destination on a populated dashboard needs layout policy.
  if List.length(ctx.pages) != 0 do
    return []
  end
  let empty = FallbackLayout { pages: [], adds: 0 }
  let layout = List.reduce(ctx.candidates,
    empty,
    fn(state, candidate) -> place(state, candidate, budget) end)
  List.flatten(for (index, page) in List.enumerate(layout.pages) do
    let page_ref = List.get(ctx.new_pages, index)
    let section_ref = List.get(ctx.new_sections, index)
    let add_page = Json.encode(json {
      op: "add_page",
      ref: page_ref,
      title: page.title,
      icon: page.icon
    })
    let add_section = Json.encode(json {
      op: "add_section",
      page: page_ref,
      ref: section_ref,
      title: "Overview"
    })
    let headings = [add_page, add_section]
    headings
      ++ List.map(List.reverse(page.candidates),
        fn candidate -> item_op(section_ref, candidate) end)
  end)
end

pub fn fallback_plan(ctx :: PlannerContext, budget :: AdmissionBudget) -> PlannerResponse!String do
  let run = Json.encode_string(ctx.run)
  let revision = case ctx.base_revision do
    Some(id) -> Json.encode_string(id)
    None -> "null"
  end
  let ops = String.join(layout_ops(ctx, budget), ",")
  decode_planner_response(ctx, """{"run":#{run},"base_revision":#{revision},"ops":[#{ops}]}""")
end
