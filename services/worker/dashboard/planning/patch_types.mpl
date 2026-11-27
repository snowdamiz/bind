from DashboardRanking import RankedCandidate
from RankIdentity import CandidateKey

pub type PageRef do
  CurrentPage(String)
  AddedPage(String)
end deriving(Eq)

pub type SectionRef do
  CurrentSection(String)
  AddedSection(String)
end deriving(Eq)

pub type ItemRef do
  CurrentItem(String)
end deriving(Eq)

pub type TextTarget do
  PageTitle(PageRef)
  SectionTitle(SectionRef)
  ItemCopy(ItemRef)
end

pub type SizePreset do
  Small
  Medium
  Large
  Wide
end deriving(Eq)

pub type PageIcon do
  Overview
  Currency
  Growth
  Usage
  Accounts
  Reliability
  Ingestion
end deriving(Eq)

pub type TimeRange do
  Days7
  Days30
  Days90
end deriving(Eq)

pub type ChartStyle do
  Line
  Area
  Bars
end deriving(Eq)

pub type PatchRetirementReason do
  NoData
  NoViews
  Duplicate
  Superseded
  BrokenReference
end deriving(Eq)

pub type CandidateOption do
  BreakdownField(String)
  RangeChoice(TimeRange)
  Comparison(Bool)
  StyleChoice(ChartStyle)
end deriving(Eq)

pub struct PatchText do
  title :: String
  description :: Option<String>
end

pub struct CandidateOffer do
  key :: CandidateKey
  fields :: List<String>
  options :: List<CandidateOption>
end

pub struct ItemEvidence do
  groupable :: Bool
  fields :: List<String>
  options :: List<CandidateOption>
  text_tokens :: List<String>
  fallback :: PatchText
end

pub struct PlannerCandidate do
  id :: String
  ranked :: RankedCandidate
  primitive :: String
  scalar_measure :: Option<String>
  evidence :: ItemEvidence
end

pub struct CurrentItemSpec do
  id :: String
  note :: Bool
  evidence :: ItemEvidence
end

pub struct CurrentSectionSpec do
  id :: String
  items :: List<CurrentItemSpec>
end

pub struct CurrentPageSpec do
  id :: String
  sections :: List<CurrentSectionSpec>
end

pub struct ScopeChoices do
  env :: List<String>
  services :: List<String>
  release :: List<String>
end deriving(Json)

pub struct PlannerInput do
  run :: String
  base_revision :: Option<String>
  ranked :: List<RankedCandidate>
  offers :: List<CandidateOffer>
  pages :: List<CurrentPageSpec>
  scope :: ScopeChoices
end

pub struct PlannerContext do
  run :: String
  base_revision :: Option<String>
  candidates :: List<PlannerCandidate>
  pages :: List<CurrentPageSpec>
  new_pages :: List<String>
  new_sections :: List<String>
  scope :: ScopeChoices
end

pub struct ScalarBinding do
  name :: String
  candidate :: PlannerCandidate
  measure :: String
end

pub struct ScopeDefaults do
  env :: Option<String>
  services :: Option<String>
  release :: Option<String>
end

pub struct GroupOption do
  value :: String
  label :: String
end

pub struct GroupSwitch do
  allowed :: List<GroupOption>
  default_field :: Option<String>
  target_items :: List<ItemRef>
end

pub type PlannerControl do
  TimeRangeControl(Option<TimeRange>, Option<Bool>)
  ScopeFilter(ScopeDefaults)
  FieldFilter(String)
  SwitchGroup(GroupSwitch)
end

pub type PatchOperation do
  AddPage(PageRef, String, PageIcon, Option<PageRef>)
  AddSection(PageRef, SectionRef, String, Option<SectionRef>)
  AddItem(SectionRef, PlannerCandidate, PatchText, SizePreset)
  SetText(TextTarget, PatchText)
  SetOption(ItemRef, CandidateOption)
  ReplaceItem(ItemRef, PlannerCandidate, PatchText)
  MoveItem(ItemRef, SectionRef, Option<ItemRef>)
  RetireItem(ItemRef, PatchRetirementReason)
  AddNote(SectionRef, String, List<ScalarBinding>)
  SetFilterBar(PageRef, List<PlannerControl>)
end

pub struct DroppedOperation do
  index :: Int
  reason :: String
end

pub struct PlannerResponse do
  run :: String
  base_revision :: Option<String>
  ops :: List<PatchOperation>
  dropped :: List<DroppedOperation>
end

pub fn size_presets() -> List<(String, SizePreset)> do
  [("s", Small), ("m", Medium), ("l", Large), ("wide", Wide)]
end

pub fn page_icons() -> List<(String, PageIcon)> do
  [("overview", Overview), ("currency", Currency), ("growth", Growth), ("usage", Usage),
    ("accounts", Accounts), ("reliability", Reliability), ("ingestion", Ingestion)]
end

pub fn time_ranges() -> List<(String, TimeRange)> do
  [("7d", Days7), ("30d", Days30), ("90d", Days90)]
end

fn chart_styles() -> List<(String, ChartStyle)> do
  [("line", Line), ("area", Area), ("bar", Bars)]
end

pub fn retirement_reasons() -> List<(String, PatchRetirementReason)> do
  [("no_data", NoData), ("no_views", NoViews), ("duplicate", Duplicate),
    ("superseded", Superseded), ("broken_reference", BrokenReference)]
end

pub fn option_wire(choice :: CandidateOption) -> (String, String) do
  case choice do
    BreakdownField(id) -> ("breakdown", Json.encode_string(id))
    RangeChoice(range) ->
      let (name, _) = List.head(List.filter(time_ranges(), fn((_, value)) -> value == range end))
      ("time.range", Json.encode_string(name))
    Comparison(enabled) -> ("compare", Json.encode_bool(enabled))
    StyleChoice(style) ->
      let (name, _) = List.head(List.filter(chart_styles(), fn((_, value)) -> value == style end))
      ("chart.style", Json.encode_string(name))
  end
end

pub fn group_fields(options :: List<CandidateOption>) -> List<String> do
  List.flat_map(options, fn option ->
    case option do
      BreakdownField(id) -> [id]
      _ -> []
    end
  end)
end

pub fn max_operations() -> Int = 128
pub fn max_controls() -> Int = 16
pub fn max_group_fields() -> Int = 16
pub fn max_bindings() -> Int = 16
pub fn title_limit() -> Int = 160
pub fn description_limit() -> Int = 500
pub fn note_limit() -> Int = 2000
pub fn binding_name_pattern() -> String = "^[a-z][a-z0-9_]{0,63}$"
