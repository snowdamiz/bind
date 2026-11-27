from AdmissionCases import verify_budgets_and_order, verify_dedup_and_replay, verify_live_threshold
from RetirementCases import verify_retirement
from ScoreCases import verify_cutoffs_and_suppression, verify_identity, verify_score

fn main() do
  verify_score()
  verify_cutoffs_and_suppression()
  verify_identity()
  verify_live_threshold()
  verify_budgets_and_order()
  verify_dedup_and_replay()
  verify_retirement()
end
