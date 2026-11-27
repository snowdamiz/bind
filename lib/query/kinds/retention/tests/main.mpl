from EventVisibility import (
  EventDeletionJournal,
  EventDeletions,
  EventIdentity,
  EventVisibilitySnapshot,
  PublishedEventMember
)
from Kinds.Retention.Retention import (
  RetentionEntity,
  RetentionPeriod,
  RetentionQuery,
  compile_retention
)
from Logs import ClickHouseLogReader, scoped_log_request
from QueryRelation import QueryWindow

fn identity(version :: Int, generation :: Int, seq :: String) -> EventIdentity!String do
  let template = U64.parse("998")?
  let record = U64.parse(seq)?
  Ok(EventIdentity {
    template_id: template,
    parser_version: version,
    generation: generation,
    rec_seq: record
  })
end

fn check() -> Unit!String do
  let project = Env.get_int("RET_PROJECT", 1)
  let published = [
    PublishedEventMember { current: identity(2, 7, "47")?, prior: Some(identity(1, 0, "47")?) },
    PublishedEventMember { current: identity(2, 7, "48")?, prior: Some(identity(1, 0, "48")?) }
  ]
  let (pending, members) = case Env.get("RET_VISIBILITY", "pending") do
    "published" -> ([],
      published
        ++ [
          PublishedEventMember { current: identity(2, 9, "50")?, prior: None },
          PublishedEventMember { current: identity(2, 9, "51")?, prior: None }
        ])
    "other" -> ([], [])
    _ -> ([9], published)
  end
  let visibility = EventVisibilitySnapshot {
    project_id: Env.get_int("RET_VISIBILITY_PROJECT", project),
    pending: pending,
    published: members,
    dirty: []
  }
  let deletions = case Env.get("RET_DELETION", "journal") do
    "project" -> EventDeletions.ProjectDeleted
    "none" -> EventDeletions.ExcludeRecords([])
    _ -> EventDeletions.ExcludeRecords([U64.parse("42")?, U64.parse("43")?])
  end
  let journal = EventDeletionJournal {
    project_id: Env.get_int("RET_JOURNAL_PROJECT", project),
    deletions: deletions
  }
  let period = case Env.get("RET_PERIOD", "day") do
    "month" -> RetentionPeriod.Month
    "week" -> RetentionPeriod.Week
    _ -> RetentionPeriod.Day
  end
  let entity = case Env.get("RET_ENTITY", "actor") do
    "account" -> RetentionEntity.Account
    _ -> RetentionEntity.Actor
  end
  let query = RetentionQuery {
    read_window: QueryWindow {
      from_ns: Env.get_int("RET_FROM_NS", 0),
      until_ns: Env.get_int("RET_UNTIL_NS", 0)
    },
    cohort_until_ns: Env.get_int("RET_COHORT_UNTIL_NS", 0),
    anchor_event_id: U64.parse("9007199254740995")?,
    return_event_id: U64.parse(Env.get("RET_RETURN_EVENT", "18446744073709551615"))?,
    entity: entity,
    period: period,
    periods_shown: Env.get_int("RET_PERIODS", 7)
  }
  let compiled = compile_retention(project, visibility, journal, query)?
  if Env.get("RET_EMIT_SQL", "") == "1" do
    println(String.trim(compiled.sql))
    println("-- parameters")
    for parameter in compiled.parameters do
      println("#{parameter.name}=#{parameter.value}")
    end
    return Ok(())
  end
  let reader = ClickHouseLogReader {
    endpoint: Env.get("RET_ENDPOINT", ""),
    user: "bind_retention_fixture",
    password: ""
  }
  let request = List.reduce(compiled.parameters,
    scoped_log_request(reader, compiled.project_id, 10000, 8192),
    fn request, parameter -> Http.query(request, parameter.name, parameter.value) end)
  let response = Http.send(Http.body(request, compiled.sql <> " FORMAT TabSeparatedRaw"))?
  if response.status != 200 do
    return Err("ClickHouse rejected compiled retention: #{response.body}")
  end
  print(response.body)
  Ok(())
end

fn main() do
  case check() do
    Ok(()) -> ()
    Err(message) -> panic(message)
  end
end
