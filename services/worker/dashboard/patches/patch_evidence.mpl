from ArchetypeInput import AuthorizedEvent
from DashboardAdmission import ExecutionHealth
from DashboardRetirement import RetirementEvidence
from PatchTypes import CandidateOption, ScopeChoices
from RankIdentity import CandidateKey
from RecordJson import JsonValue

pub struct PatchBase do
  project_id :: Int
  run :: String
  revision :: Option<String>
  snapshot :: String
end

## The trusted execution stage supplies the exact Query IR it checked.
pub struct CandidateAdmission do
  key :: CandidateKey
  primitive :: String
  query :: Json
  health :: ExecutionHealth
  fields :: List<String>
  group_fields :: List<String>
end

## Evidence for current items is scoped to the authorized base revision.
pub struct CurrentAdmission do
  item :: String
  query :: Json
  fields :: List<String>
  group_fields :: List<String>
  options :: List<CandidateOption>
end

pub struct ItemFields do
  fields :: List<String>
  group_fields :: List<String>
end

pub struct PatchEvidence do
  candidates :: List<CandidateAdmission>
  current :: List<CurrentAdmission>
  retirements :: Map<String, RetirementEvidence>
  suppressed_renames :: List<(String, String)>
  events :: List<AuthorizedEvent>
  scope :: ScopeChoices
  now :: Int
end
