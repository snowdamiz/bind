from DeletionJournal import read_project_deletions
from EventVisibility import EventDeletions

fn run() -> String!String do
  let pool = Pool.open(Env.get("JOURNAL_TEST_PG", ""), 1, 1, 3000)?
  let project = Env.get_int("JOURNAL_TEST_PROJECT", 1)
  let org = Env.get("JOURNAL_TEST_ORG", "00000000-0000-0000-0000-000000000001")
  let result = read_project_deletions(pool, org, project)
  Pool.close(pool)
  let decision = result?
  let text = case decision.journal.deletions do
    EventDeletions.ProjectDeleted -> "project_deleted"
    EventDeletions.ExcludeRecords(records) -> String.join(List.map(records, U64.to_string), ",")
  end
  Ok("#{decision.epoch}|#{decision.journal.project_id}|#{text}")
end

fn main() do
  case run() do
    Ok(value) -> println(value)
    Err(reason) ->
      io_eprintln(reason)
      Process.exit(1)
  end
end
