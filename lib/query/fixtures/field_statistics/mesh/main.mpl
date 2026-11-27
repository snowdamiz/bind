from EventVisibility import (
  EventDeletionJournal,
  EventDeletions,
  EventIdentity,
  EventVisibilitySnapshot,
  PublishedEventMember
)
from FieldStatistics import StatisticsField, read_field_statistics
from Logs import ClickHouseLogReader
from QueryRelation import ParserFieldEra, ReadFieldSlot, ReadFieldType, ResolvedReadField

fn field(id :: String,
  kind :: ReadFieldType,
  slot :: ReadFieldSlot,
  next :: ReadFieldSlot,
  disclose :: Bool) -> StatisticsField!String do
  let template = U64.parse("10")?
  Ok(StatisticsField {
    field: ResolvedReadField {
      field_id: id,
      event_id: U64.parse("1")?,
      field_type: kind,
      eras: [
        ParserFieldEra { template_id: template, parser_version: 1, slot: slot },
        ParserFieldEra { template_id: template, parser_version: 2, slot: next }
      ]
    },
    include_top_values: disclose
  })
end

fn identity(version :: Int, generation :: Int, sequence :: String) -> EventIdentity!String do
  Ok(EventIdentity {
    template_id: U64.parse("10")?,
    parser_version: version,
    generation: generation,
    rec_seq: U64.parse(sequence)?
  })
end

fn run() -> Unit!String do
  let project = Env.get_int("STATS_PROJECT", 1)
  let until = Env.get_int("STATS_UNTIL_NS", 0)
  let event = U64.parse("1")?
  let extra = ReadFieldSlot.ExtraSlot
  let fixed = ReadFieldSlot.FixedSlot(1)
  let inventory = [
    field("fld_amount", ReadFieldType.IntegerField, fixed, extra, false)?,
    field("fld_category", ReadFieldType.TextField, fixed, fixed, true)?,
    field("fld_distinct",
      ReadFieldType.TextField,
      ReadFieldSlot.FixedSlot(2),
      ReadFieldSlot.FixedSlot(2),
      true)?,
    field("fld_secret",
      ReadFieldType.TextField,
      ReadFieldSlot.FixedSlot(3),
      ReadFieldSlot.FixedSlot(3),
      false)?,
    field("fld_owner",
      ReadFieldType.TextField,
      ReadFieldSlot.ActorSlot,
      ReadFieldSlot.ActorSlot,
      false)?,
    field("fld_ratio", ReadFieldType.FloatField, extra, extra, false)?
  ]
  let overflow = for index in 0..33 do
    field("fld_overflow#{index}", ReadFieldType.TextField, extra, extra, false)?
  end
  let present = inventory ++ overflow
  let snapshot = EventVisibilitySnapshot {
    project_id: project,
    pending: [2],
    dirty: [],
    published: [
      PublishedEventMember { current: identity(2, 3, "990")?, prior: Some(identity(1, 0, "990")?) }
    ]
  }
  let journal = EventDeletionJournal {
    project_id: project,
    deletions: EventDeletions.ExcludeRecords([U64.parse("991")?])
  }
  let reader = ClickHouseLogReader {
    endpoint: Env.get("STATS_CLICKHOUSE", ""),
    user: "fixture_stats",
    password: ""
  }
  let row = read_field_statistics(reader, project, until, snapshot, journal, event, present)?
  println(Json.encode(row))
  Ok(())
end

fn main() do
  case run() do
    Ok(_) -> ()
    Err(reason) ->
      io_eprintln(reason)
      Process.exit(1)
  end
end
