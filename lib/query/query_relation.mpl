from EventVisibility import (
  EventDeletions,
  EventDeletionJournal,
  EventVisibilitySnapshot,
  compile_event_predicate
)

pub struct QueryWindow do
  from_ns :: Int
  until_ns :: Int
end

pub type RelationSource do
  LogRows
  EventRows(EventVisibilitySnapshot, List<U64>)
end

pub type ReadFieldType do
  TextField
  IntegerField
  FloatField
  BoolField
  TimestampField
  JsonField
end

pub type ReadFieldSlot do
  FixedSlot(Int)
  ExtraSlot
  ActorSlot
  AccountSlot
end

pub struct ParserFieldEra do
  template_id :: U64
  parser_version :: Int
  slot :: ReadFieldSlot
end

pub struct ResolvedReadField do
  field_id :: String
  event_id :: U64
  field_type :: ReadFieldType
  eras :: List<ParserFieldEra>
end

pub struct QueryParameter do
  name :: String
  value :: String
end

pub struct ScopedRelation do
  project_id :: Int
  sql :: String
  parameters :: List<QueryParameter>
end

## Combine compiler-owned SQL and tag each range with its period index.
## The caller supplies only compiler-owned order columns and placeholder names.
pub fn combine_query_periods(current :: ScopedRelation,
  previous :: Option<ScopedRelation>,
  varying_names :: List<String>,
  order_by :: String) -> ScopedRelation!String do
  let first = "SELECT 0 AS period, current_rows.*\nFROM (\n#{current.sql}\n) AS current_rows"
  let (branches, parameters) = case previous do
    None -> (first, current.parameters)
    Some(statement) ->
      if statement.project_id != current.project_id do
        return Err("comparison ranges must share an authorized project")
      end
      let previous_sql = List.reduce(varying_names, statement.sql, fn(sql, name) ->
        String.replace(sql, "{#{name}:", "{previous_#{name}:")
      end)
      let renames = Map.from_list(List.map(varying_names,
        fn name -> ("param_#{name}", "param_previous_#{name}") end))
      let shared = Map.from_list(List.map(current.parameters, fn parameter -> (parameter.name, parameter.value) end))
      for parameter in statement.parameters when !Map.has_key(renames, parameter.name) do
        if !Map.has_key(shared, parameter.name) || Map.get(shared, parameter.name) != parameter.value do
          return Err("comparison compiler must declare every varying SQL binding")
        end
      end
      let bindings = for parameter in statement.parameters when Map.has_key(renames, parameter.name) do
        %{parameter | name: Map.get(renames, parameter.name)}
      end
      let second = "SELECT 1 AS period, previous_rows.*\nFROM (\n#{previous_sql}\n) AS previous_rows"
      (first <> "\nUNION ALL\n" <> second, current.parameters ++ bindings)
  end
  let sql = "SELECT * FROM (\n#{branches}\n) ORDER BY period, #{order_by}\n"
  if Bytes.length(Bytes.from_utf8(sql)) > 196608 do
    return Err("comparison exceeds the ClickHouse SQL body budget")
  end
  Ok(%{current | sql: sql, parameters: parameters})
end

fn column_type(kind :: ReadFieldType) -> String do
  case kind do
    TextField -> "String"
    IntegerField -> "Int64"
    FloatField -> "Float64"
    BoolField -> "Bool"
    TimestampField -> "DateTime64(3, 'UTC')"
    JsonField -> "String"
  end
end

fn fixed_column(kind :: ReadFieldType, index :: Int) -> String!String do
  let (prefix, maximum) = case kind do
    TextField -> ("s", 24)
    IntegerField -> ("i", 12)
    FloatField -> ("f", 12)
    BoolField -> ("b", 4)
    TimestampField -> ("t", 4)
    JsonField -> return Err("JSON fields require overflow storage")
  end
  if index < 1 || index > maximum do
    return Err("registry field slot is outside the event storage layout")
  end
  let digits = if index < 10 do
    "0#{index}"
  else
    "#{index}"
  end
  Ok(prefix <> digits)
end

fn overflow_column(field :: ResolvedReadField) -> String do
  let field_key = "unhex('#{Bytes.to_hex(Bytes.from_utf8(field.field_id))}')"
  let value = "if(mapContains(extra, #{field_key}), extra[#{field_key}], NULL)"
  case field.field_type do
    TextField -> value
    IntegerField -> "toInt64OrNull(#{value})"
    FloatField -> "toFloat64OrNull(#{value})"
    BoolField -> "multiIf(#{value} = 'true', true, #{value} = 'false', false, NULL)"
    TimestampField -> "fromUnixTimestamp64Milli(toInt64OrNull(#{value}), 'UTC')"
    JsonField -> value
  end
end

fn era_projection(field :: ResolvedReadField, era :: ParserFieldEra) -> String!String do
  if era.parser_version < 1 || era.parser_version > 4294967295 do
    return Err("registry parser version is outside UInt32")
  end
  let value = case era.slot do
    FixedSlot(index) -> fixed_column(field.field_type, index)?
    ExtraSlot -> overflow_column(field)
    ActorSlot -> entity_projection(field.field_type, "actor")?
    AccountSlot -> entity_projection(field.field_type, "account")?
  end
  Ok("template_id = #{U64.to_string(era.template_id)} AND parser_version = #{era.parser_version}, #{value}")
end

fn entity_projection(kind :: ReadFieldType, column :: String) -> String!String do
  case kind do
    TextField -> Ok("nullIf(#{column}, '')")
    _ -> Err("registry entity slots require a text field")
  end
end

fn field_projection(field :: ResolvedReadField, index :: Int, allow_unbound :: Bool) -> String!String do
  if !String.starts_with(field.field_id, "fld_")
    || Bytes.length(Bytes.from_utf8(field.field_id)) > 128 do
    return Err("registry field ID is invalid")
  end
  let nullable = "Nullable(#{column_type(field.field_type)})"
  let missing = "CAST(NULL AS #{nullable})"
  if allow_unbound && List.length(field.eras) == 0 do
    return Ok("#{missing} AS f#{index}")
  end
  if List.length(field.eras) == 0 || List.length(field.eras) > 256 do
    return Err("query field requires 1 to 256 authoritative parser eras")
  end
  let seen = Set.from_list(List.map(field.eras,
    fn era -> "#{U64.to_string(era.template_id)}/#{era.parser_version}" end))
  if Set.size(seen) != List.length(field.eras) do
    return Err("query field has duplicate parser era bindings")
  end
  let eras = for era in field.eras do
    era_projection(field, era)?
  end
  let values = String.join(eras, ", ")
  Ok("if(event_id = #{U64.to_string(field.event_id)}, multiIf(#{values}, #{missing}), #{missing}) AS f#{index}")
end

## Compile record exclusions for a query that reads bind.logs.
pub fn compile_log_deletion_filter(project_id :: Int,
  journal :: EventDeletionJournal) -> String!String do
  if project_id < 1 || project_id > 4_294_967_295 || journal.project_id != project_id do
    return Err("query and deletion journal require the same authorized project")
  end
  case journal.deletions do
    ProjectDeleted -> Ok("0")
    ExcludeRecords(records) ->
      let count = List.length(records)
      if count > 1024 do
        return Err("log deletion journal exceeds 1024 record identities")
      end
      if count == 0 do
        return Ok("1")
      end
      Ok("rec_seq NOT IN (#{String.join(List.map(records, U64.to_string), ",")})")
  end
end

fn compile_log_relation(project_id :: Int,
  window :: QueryWindow,
  journal :: EventDeletionJournal,
  extra_columns :: String,
  visibility :: String) -> ScopedRelation!String do
  if window.from_ns >= window.until_ns do
    return Err("query requires a nonempty half-open time window")
  end
  let deletions = compile_log_deletion_filter(project_id, journal)?
  emit_relation(project_id, "bind.logs", ", body" <> extra_columns,
    "project_id = #{project_id} AND #{deletions}#{visibility}", "fromUnixTimestamp64Nano",
    window.from_ns, window.until_ns)
end

## The private chat relation carries the storage TTL capped by current policy.
pub fn compile_chat_log_relation(project_id :: Int,
  window :: QueryWindow,
  journal :: EventDeletionJournal,
  retention_days :: Int) -> ScopedRelation!String do
  if retention_days < 1 || retention_days > 65_535 do
    return Err("invalid chat log retention")
  end
  # Match the logs table TTL's DateTime conversion and UTC day arithmetic.
  let stored = "toUnixTimestamp(toDateTime(ts, 'UTC') + toIntervalDay(retention_days))"
  let policy = "toInt64(toUnixTimestamp(toDateTime(ts, 'UTC'))) + toInt64(86400) * {chat_retention_days:UInt16}"
  let relation = compile_log_relation(project_id, window, journal,
    ", least(#{stored}, #{policy}) AS source_expires_s",
    "\n  AND source_expires_s > toUnixTimestamp(now('UTC'))")?
  Ok(%{relation | parameters: relation.parameters ++ [
    QueryParameter { name: "param_chat_retention_days", value: "#{retention_days}" }
  ]})
end

fn ceil_millisecond(ns :: Int) -> Int do
  let base = ns / 1000000
  if ns > 0 && ns % 1000000 != 0 do
    base + 1
  else
    base
  end
end

## The caller supplies a current journal decision and fields resolved by ID under
## the same authorized registry context. Exposed field aliases follow input order.
pub fn compile_relation(project_id :: Int,
  window :: QueryWindow,
  source :: RelationSource,
  journal :: EventDeletionJournal,
  fields :: List<ResolvedReadField>) -> ScopedRelation!String do
  if List.length(fields) > 32 do
    return Err("query relation may select up to 32 registry fields")
  end
  compile_scoped_relation(project_id, window, source, journal, fields, false)
end

## An event-wide aggregate uses the SQL byte budget instead of the interactive
## projection limit. It still reads one event type under the same predicates.
pub fn compile_event_statistics_relation(project_id :: Int,
  window :: QueryWindow,
  snapshot :: EventVisibilitySnapshot,
  journal :: EventDeletionJournal,
  event_id :: U64,
  fields :: List<ResolvedReadField>) -> ScopedRelation!String do
  compile_scoped_relation(project_id, window, EventRows(snapshot, [event_id]), journal, fields, true)
end

fn compile_scoped_relation(project_id :: Int,
  window :: QueryWindow,
  source :: RelationSource,
  journal :: EventDeletionJournal,
  fields :: List<ResolvedReadField>,
  allow_unbound :: Bool) -> ScopedRelation!String do
  if project_id < 1 || project_id > 4294967295 || journal.project_id != project_id do
    return Err("query and deletion journal require the same authorized project")
  end
  if window.from_ns >= window.until_ns do
    return Err("query requires a nonempty half-open time window")
  end
  case source do
    LogRows ->
      if List.length(fields) != 0 do
        return Err("log relations cannot select registry fields")
      end
      compile_log_relation(project_id, window, journal, "", "")
    EventRows(snapshot, event_ids) ->
      if snapshot.project_id != project_id
        || List.length(event_ids) == 0
        || List.length(event_ids) > 64 do
        return Err("event relation requires 1 to 64 event IDs for the authorized project")
      end
      let visible = compile_event_predicate(snapshot, journal)?
      let ids = String.join(List.map(event_ids, U64.to_string), ",")
      let selected = for (index, field) in List.enumerate(fields) do
        if !List.contains(event_ids, field.event_id) do
          return Err("registry field is outside the selected event source")
        end
        field_projection(field, index, allow_unbound)?
      end
      let extra = ", " <> String.join(["actor", "account"] ++ selected, ", ")
      emit_relation(project_id,
        "bind.events",
        extra,
        "#{visible.sql} AND event_id IN (#{ids})",
        "fromUnixTimestamp64Milli",
        ceil_millisecond(window.from_ns),
        ceil_millisecond(window.until_ns))
  end
end

## Read visible events across all event types under the authorized project.
pub fn compile_project_events_relation(project_id :: Int,
  window :: QueryWindow,
  snapshot :: EventVisibilitySnapshot,
  journal :: EventDeletionJournal) -> ScopedRelation!String do
  if snapshot.project_id != project_id || window.from_ns >= window.until_ns do
    return Err("project event relation requires an authorized project and a nonempty window")
  end
  let visible = compile_event_predicate(snapshot, journal)?
  emit_relation(project_id, "bind.events", ", actor, account", visible.sql, "fromUnixTimestamp64Milli",
    ceil_millisecond(window.from_ns), ceil_millisecond(window.until_ns))
end

fn emit_relation(project_id :: Int,
  table :: String,
  extra_columns :: String,
  predicate :: String,
  time_fn :: String,
  start :: Int,
  stop :: Int) -> ScopedRelation!String do
  let sql = """
SELECT ts, rec_seq, event_id, template_id, env, service, release, severity#{extra_columns}
FROM #{table}
WHERE #{predicate}
  AND ts >= #{time_fn}({read_from:Int64}, 'UTC')
  AND ts < #{time_fn}({read_until:Int64}, 'UTC')
"""
  if Bytes.length(Bytes.from_utf8(sql)) > 196608 do
    return Err("query relation exceeds the ClickHouse SQL body budget")
  end
  Ok(ScopedRelation {
    project_id: project_id,
    sql: sql,
    parameters: [
      QueryParameter { name: "param_read_from", value: "#{start}" },
      QueryParameter { name: "param_read_until", value: "#{stop}" }
    ]
  })
end
