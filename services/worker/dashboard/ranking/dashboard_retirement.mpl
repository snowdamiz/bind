pub type ItemOrigin do
  Agent
  User
  System
end deriving(Eq)

pub struct ItemOwnership do
  origin :: ItemOrigin
  pinned :: Bool
  user_modified :: List<String>
end

pub type FieldStatus do
  CurrentFields
  RetiredFieldWithRepair
  RetiredFieldWithoutRepair
end deriving(Json)

pub struct RetirementEvidence do
  created_at :: Int
  no_data_days :: Int
  item_views_30d :: Int
  page_views_30d :: Int
  fields :: FieldStatus
end deriving(Json)

pub type RetirementReason do
  BrokenReference
  NoData
  NoViews
end deriving(Eq)

pub fn retirement_reason(ownership :: ItemOwnership, evidence :: RetirementEvidence,
  now :: Int) -> Option<RetirementReason> do
  if ownership.origin != ItemOrigin.Agent || ownership.pinned || List.length(ownership.user_modified) > 0 do
    return None
  end
  if evidence.created_at < 0 || evidence.created_at > now do
    return None
  end
  let age = now - evidence.created_at
  if age < 7 * 86_400 do
    return None
  end
  case evidence.fields do
    RetiredFieldWithoutRepair -> return Some(RetirementReason.BrokenReference)
    _ -> ()
  end
  if age >= 14 * 86_400 && evidence.no_data_days >= 14 do
    Some(RetirementReason.NoData)
  else if age >= 30 * 86_400 && evidence.item_views_30d == 0 && evidence.page_views_30d >= 10 do
    Some(RetirementReason.NoViews)
  else
    None
  end
end
