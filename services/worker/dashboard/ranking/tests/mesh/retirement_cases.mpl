from DashboardRetirement import (
  FieldStatus, ItemOrigin, ItemOwnership, RetirementEvidence, RetirementReason, retirement_reason
)
from RankingFixture import check, now

pub fn verify_retirement() -> Unit do
  let day = 86_400
  let agent = ItemOwnership { origin: ItemOrigin.Agent, pinned: false, user_modified: [] }
  let broken = RetirementEvidence { created_at: now() - 7 * day, no_data_days: 0,
    item_views_30d: 0, page_views_30d: 0, fields: FieldStatus.RetiredFieldWithoutRepair }
  check(retirement_reason(agent, broken, now()) == Some(RetirementReason.BrokenReference), "seven day age cutoff")
  let young = %{broken | created_at: now() - 7 * day + 1}
  check(retirement_reason(agent, young, now()) == None, "young broken item protected")
  let repairable = %{broken | fields: FieldStatus.RetiredFieldWithRepair}
  check(retirement_reason(agent, repairable, now()) == None, "repairable reference is not retirement eligible")
  let empty = %{broken | created_at: now() - 14 * day, fields: FieldStatus.CurrentFields, no_data_days: 14}
  check(retirement_reason(agent, empty, now()) == Some(RetirementReason.NoData), "14-day no-data streak")
  check(retirement_reason(agent, %{empty | no_data_days: 13}, now()) == None, "13 days is too short")
  let ignored = %{empty | created_at: now() - 30 * day, no_data_days: 0, page_views_30d: 10}
  check(retirement_reason(agent, ignored, now()) == Some(RetirementReason.NoViews), "30 uninvolved days on active page")
  check(retirement_reason(agent, %{ignored | page_views_30d: 9}, now()) == None, "inactive page protects item")
  check(retirement_reason(agent, %{ignored | item_views_30d: 1}, now()) == None, "viewed item protected")
  check(retirement_reason(agent, %{ignored | created_at: now() - 30 * day + 1}, now()) == None, "complete view window required")
  let protected = [%{agent | origin: ItemOrigin.User}, %{agent | origin: ItemOrigin.System},
    %{agent | pinned: true}, %{agent | user_modified: ["title"]}]
  let _ = for item in protected do
    check(retirement_reason(item, broken, now()) == None
      && retirement_reason(item, empty, now()) == None && retirement_reason(item, ignored, now()) == None,
      "ownership and pin protections apply to every reason")
  end
  println("PASS retirement evidence boundaries and user, system, pin and edit protections")
end
