from CandidatePayload import compare_ids
from DashboardRanking import RankedCandidate, RankedPresentation, publish_minimum
from DashboardRetirement import ItemOrigin, ItemOwnership
from RankIdentity import CandidateKey, ItemIdentity, duplicates, key_string

pub struct VisibleItem do
  identity :: ItemIdentity
  ownership :: ItemOwnership
end

pub struct VisibleSection do
  id :: String
  items :: List<VisibleItem>
end

pub struct VisiblePage do
  id :: String
  sections :: List<VisibleSection>
end

pub struct AdmissionBudget do
  items_per_page :: Int
  sections_per_page :: Int
  tiles_per_section :: Int
  pages_per_dashboard :: Int
  agent_items_per_dashboard :: Int
  suggestions_per_project :: Int
  adds_this_run :: Int
  new_pages_this_run :: Int
end

pub fn default_budget() -> AdmissionBudget do
  AdmissionBudget { items_per_page: 12, sections_per_page: 4, tiles_per_section: 4,
    pages_per_dashboard: 8, agent_items_per_dashboard: 60, suggestions_per_project: 10,
    adds_this_run: 60, new_pages_this_run: 8 }
end

pub type ExecutionHealth do
  Healthy
  Unhealthy
end deriving(Eq)

## Page and section references have already been resolved by the caller.
pub struct AddRequest do
  key :: CandidateKey
  primitive :: String
  page :: String
  section :: String
  health :: ExecutionHealth
end

pub struct OpenSuggestion do
  key :: CandidateKey
  expires_at :: Int
end

pub struct ScoredAddition do
  request :: AddRequest
  presentation :: RankedPresentation
end

pub struct AddSuggestion do
  addition :: ScoredAddition
  expires_at :: Int
end

pub struct Admission do
  additions :: List<ScoredAddition>
  suggestions :: List<AddSuggestion>
end

struct Choice do
  position :: Int
  addition :: ScoredAddition
end

struct PageUse do
  items :: Int
  tiles_by_section :: Map<String, Int>
end

struct AdmissionState do
  pages :: Map<String, PageUse>
  agent_items :: Int
  new_pages :: Int
  visible :: List<ItemIdentity>
  selected :: List<Choice>
  deferred :: List<Choice>
end

pub fn visible_items(pages :: List<VisiblePage>) -> List<VisibleItem> do
  List.flat_map(pages, fn page -> List.flat_map(page.sections, fn section -> section.items end) end)
end

fn layout_use(pages :: List<VisiblePage>) -> AdmissionState do
  let items = visible_items(pages)
  let page_usage = for page in pages do
    let items_on_page = List.flat_map(page.sections, fn section -> section.items end)
    let sections = for section in page.sections do
      let tiles = List.filter(section.items, fn item -> item.identity.primitive == "metric_tile" end)
      (section.id, List.length(tiles))
    end
    (page.id, PageUse { items: List.length(items_on_page), tiles_by_section: Map.from_list(sections) })
  end
  let agent = List.filter(items, fn item -> item.ownership.origin == ItemOrigin.Agent end)
  AdmissionState { pages: Map.from_list(page_usage), agent_items: List.length(agent), new_pages: 0,
    visible: List.map(items, fn item -> item.identity end), selected: [], deferred: [] }
end

fn compare_choices(a :: Choice, b :: Choice) -> Int do
  if a.addition.presentation.score > b.addition.presentation.score do
    return -1
  end
  if a.addition.presentation.score < b.addition.presentation.score do
    return 1
  end
  let key_order = compare_ids(key_string(a.addition.request.key), key_string(b.addition.request.key))
  if key_order != 0 do return key_order end
  let primitive_order = compare_ids(a.addition.request.primitive, b.addition.request.primitive)
  if primitive_order != 0 do return primitive_order end
  let page_order = compare_ids(a.addition.request.page, b.addition.request.page)
  if page_order != 0 do return page_order end
  compare_ids(a.addition.request.section, b.addition.request.section)
end

fn requests_with_scores(ranked :: List<RankedCandidate>, requests :: List<AddRequest>) -> List<Choice> do
  let groups = Map.from_list(List.map(ranked, fn row -> (row.candidate.key, row.presentations) end))
  let choices = for (position, request) in List.enumerate(requests) when request.health == ExecutionHealth.Healthy do
    let key = key_string(request.key)
    if Map.has_key(groups, key) do
      let presentation = List.find(Map.get(groups, key), fn row -> row.identity.primitive == request.primitive end)
      case presentation do
        Some(row) -> [Choice { position: position, addition: ScoredAddition { request: request, presentation: row } }]
        None -> []
      end
    else
      []
    end
  end
  List.sort(List.flatten(choices), compare_choices)
end

fn below(used :: Int, budget :: Int, hard_limit :: Int) -> Bool do
  used < budget && used < hard_limit
end

fn select_addition(state :: AdmissionState, choice :: Choice, budget :: AdmissionBudget) -> AdmissionState do
  let request = choice.addition.request
  let view = choice.addition.presentation
  if List.any(state.visible, fn item -> duplicates(view.identity, item) end) do
    return state
  end
  let limits = default_budget()
  if view.score < publish_minimum()
    || !below(List.length(state.selected), budget.adds_this_run, limits.adds_this_run)
    || !below(state.agent_items, budget.agent_items_per_dashboard, limits.agent_items_per_dashboard) do
    return %{state | deferred: [choice] ++ state.deferred}
  end
  let new_page = !Map.has_key(state.pages, request.page)
  if new_page && (!below(Map.size(state.pages), budget.pages_per_dashboard, limits.pages_per_dashboard)
    || !below(state.new_pages, budget.new_pages_this_run, limits.new_pages_this_run)) do
    return %{state | deferred: [choice] ++ state.deferred}
  end
  let page = if new_page do PageUse { items: 0, tiles_by_section: Map.new() } else Map.get(state.pages, request.page) end
  let new_section = !Map.has_key(page.tiles_by_section, request.section)
  let tiles = if new_section do 0 else Map.get(page.tiles_by_section, request.section) end
  let tile = request.primitive == "metric_tile"
  if !below(page.items, budget.items_per_page, limits.items_per_page)
    || (new_section && !below(Map.size(page.tiles_by_section), budget.sections_per_page, limits.sections_per_page))
    || (tile && !below(tiles, budget.tiles_per_section, limits.tiles_per_section)) do
    return %{state | deferred: [choice] ++ state.deferred}
  end
  let tile_count = tiles + if tile do 1 else 0 end
  let updated = PageUse { items: page.items + 1,
    tiles_by_section: Map.put(page.tiles_by_section, request.section, tile_count) }
  %{state | pages: Map.put(state.pages, request.page, updated), agent_items: state.agent_items + 1,
    new_pages: state.new_pages + if new_page do 1 else 0 end,
    visible: [view.identity] ++ state.visible, selected: [choice] ++ state.selected}
end

fn collect_suggestions(remaining :: List<Choice>, visible :: List<ItemIdentity>,
  open_keys :: List<CandidateKey>, slots :: Int, expires_at :: Int) -> List<AddSuggestion> do
  if slots <= 0 do return [] end
  case remaining do
    [] -> []
    choice :: rest ->
      let key = choice.addition.request.key
      let identity = choice.addition.presentation.identity
      if List.contains(open_keys, key) || List.any(visible, fn item -> duplicates(identity, item) end) do
        collect_suggestions(rest, visible, open_keys, slots, expires_at)
      else
        let suggestion = AddSuggestion { addition: choice.addition, expires_at: expires_at }
        [suggestion] ++ collect_suggestions(rest, [identity] ++ visible, [key] ++ open_keys, slots - 1, expires_at)
      end
  end
end

## Rank determines the cuts. Surviving live additions keep the request order.
pub fn admit_additions(ranked :: List<RankedCandidate>, requests :: List<AddRequest>, pages :: List<VisiblePage>,
  open :: List<OpenSuggestion>, budget :: AdmissionBudget, now :: Int) -> Admission do
  let choices = requests_with_scores(ranked, requests)
  let state = List.reduce(choices, layout_use(pages), fn state, choice -> select_addition(state, choice, budget) end)
  let active = List.filter(open, fn item -> item.expires_at > now end)
  let keys = List.map(active, fn item -> item.key end)
  let capacity = Math.min(budget.suggestions_per_project, default_budget().suggestions_per_project)
  let occupied = List.length(active)
  let slots = if capacity > occupied do capacity - occupied else 0 end
  let suggestions = collect_suggestions(List.reverse(state.deferred), state.visible, keys, slots, now + 30 * 86_400)
  let ordered = List.sort(state.selected, fn(a, b) do
    if a.position < b.position do -1 else if a.position > b.position do 1 else 0 end
  end)
  Admission { additions: List.map(ordered, fn item -> item.addition end), suggestions: suggestions }
end
