from EventVisibility import EventDeletionJournal, EventVisibilitySnapshot
from Kinds.Breakdown.Compiler import BreakdownFilter, compile_event_filters
from QueryRelation import (
  QueryParameter,
  QueryWindow,
  ReadFieldType,
  RelationSource,
  ResolvedReadField,
  ScopedRelation,
  compile_relation
)

pub type TimelineEntity do
  Actor(String)
  Account(String)
end

pub type TimelineColumn do
  Env
  Service
  Release
  Severity
  RegistryField(String)
end

pub type TimelineComparison do
  Eq
  Ne
  Gt
  Gte
  Lt
  Lte
end

pub type TimelineValue do
  Text(String)
  Integer(Int)
  Number(Float)
  Boolean(Bool)
  TimestampMillis(Int)
end

pub type TimelineFilter do
  Compare(TimelineColumn, TimelineComparison, TimelineValue)
  In(TimelineColumn, List<TimelineValue>)
  Contains(TimelineColumn, String)
  Exists(TimelineColumn)
end

pub struct TimelineCursor do
  ts_ms :: Int
  rec_seq :: U64
end

pub type TimelineOrder do
  Ascending
  Descending
end

pub type TimelinePageIdentity do
  Builtin(TimelineEntity)
  Registered(String, List<U64>)
end

pub struct TimelinePage do
  identity :: TimelinePageIdentity
  order :: TimelineOrder
  limit :: Int
  cursor :: Option<TimelineCursor>
end

pub struct EntityTimeline do
  entity :: TimelineEntity
  fields :: List<ResolvedReadField>
  filters :: List<TimelineFilter>
  page_after :: Option<TimelineCursor>
  page_before :: Option<TimelineCursor>
  limit :: Int
end

type TimelineColumnType do
  RegistryType(ReadFieldType)
  SeverityType
end

struct TimelinePredicate do
  sql :: String
  parameters :: List<QueryParameter>
end

fn bind(name :: String, value :: String) -> QueryParameter do
  QueryParameter { name: "param_#{name}", value: value }
end

fn text_bytes(value :: String) -> String!String do
  let bytes = Bytes.from_utf8(value)
  if Bytes.length(bytes) > 1024 do
    return Err("timeline text parameter exceeds 1024 bytes")
  end
  # ClickHouse decodes HTTP String bindings as escaped text. Hex preserves the input bytes.
  Ok(Bytes.to_hex(bytes))
end

fn text_sql(name :: String) -> String do
  "unhex({#{name}:String})"
end

fn column_sql(column :: TimelineColumn,
  fields :: List<ResolvedReadField>) -> (String, TimelineColumnType)!String do
  let text = TimelineColumnType.RegistryType(ReadFieldType.TextField)
  case column do
    TimelineColumn.Env -> Ok(("env", text))
    TimelineColumn.Service -> Ok(("service", text))
    TimelineColumn.Release -> Ok(("release", text))
    TimelineColumn.Severity -> Ok(("severity", TimelineColumnType.SeverityType))
    TimelineColumn.RegistryField(id) ->
      for (index, field) in List.enumerate(fields) do
        if field.field_id == id do
          return Ok(("f#{index}", TimelineColumnType.RegistryType(field.field_type)))
        end
      end
      Err("timeline filter field must be in the resolved registry projection")
  end
end

fn comparison_sql(comparison :: TimelineComparison) -> String do
  case comparison do
    TimelineComparison.Eq -> "="
    TimelineComparison.Ne -> "!="
    TimelineComparison.Gt -> ">"
    TimelineComparison.Gte -> ">="
    TimelineComparison.Lt -> "<"
    TimelineComparison.Lte -> "<="
  end
end

fn value_sql(kind :: TimelineColumnType,
  name :: String,
  value :: TimelineValue) -> (String, QueryParameter)!String do
  case (kind, value) do
    (TimelineColumnType.RegistryType(ReadFieldType.TextField), TimelineValue.Text(text)) -> Ok((text_sql(name),
      bind(name, text_bytes(text)?)))
    (TimelineColumnType.RegistryType(ReadFieldType.JsonField), TimelineValue.Text(text)) -> Ok((text_sql(name),
      bind(name, text_bytes(text)?)))
    (TimelineColumnType.RegistryType(ReadFieldType.IntegerField), TimelineValue.Integer(number)) -> Ok(("{#{name}:Int64}",
      bind(name, "#{number}")))
    (TimelineColumnType.RegistryType(ReadFieldType.FloatField), TimelineValue.Number(number)) ->
      let encoded = "#{number}"
      if encoded == "NaN" || encoded == "inf" || encoded == "-inf" do
        return Err("timeline float filter must be finite")
      end
      Ok(("{#{name}:Float64}", bind(name, encoded)))
    (TimelineColumnType.RegistryType(ReadFieldType.BoolField), TimelineValue.Boolean(flag)) -> Ok(("{#{name}:Bool}",
      bind(name, "#{flag}")))
    (TimelineColumnType.RegistryType(ReadFieldType.TimestampField), TimelineValue.TimestampMillis(ms)) ->
      Ok(("fromUnixTimestamp64Milli({#{name}:Int64}, 'UTC')", bind(name, "#{ms}")))
    (TimelineColumnType.SeverityType, TimelineValue.Integer(number)) ->
      if number < 0 || number > 255 do
        return Err("timeline severity is outside UInt8")
      end
      Ok(("{#{name}:UInt8}", bind(name, "#{number}")))
    _ -> Err("timeline filter value does not match its column type")
  end
end

fn compile_filter(index :: Int,
  filter :: TimelineFilter,
  fields :: List<ResolvedReadField>) -> TimelinePredicate!String do
  let name = "timeline_filter_#{index}"
  case filter do
    TimelineFilter.Compare(target, comparison, value) ->
      let (column, kind) = column_sql(target, fields)?
      let (expression, parameter) = value_sql(kind, name, value)?
      Ok(TimelinePredicate {
        sql: "#{column} #{comparison_sql(comparison)} #{expression}",
        parameters: [parameter]
      })
    TimelineFilter.In(target, values) ->
      let (column, kind) = column_sql(target, fields)?
      if List.length(values) == 0 || List.length(values) > 16 do
        return Err("timeline IN filter requires 1 to 16 values")
      end
      let terms = for (offset, value) in List.enumerate(values) do
        value_sql(kind, "#{name}_#{offset}", value)?
      end
      let expressions = List.map(terms, fn((expression, _)) -> expression end)
      let parameters = List.map(terms, fn((_, parameter)) -> parameter end)
      Ok(TimelinePredicate {
        sql: "#{column} IN (#{String.join(expressions, ", ")})",
        parameters: parameters
      })
    TimelineFilter.Contains(target, value) ->
      let (column, kind) = column_sql(target, fields)?
      case kind do
        TimelineColumnType.RegistryType(ReadFieldType.TextField) ->
          Ok(TimelinePredicate {
            sql: "position(#{column}, #{text_sql(name)}) > 0",
            parameters: [bind(name, text_bytes(value)?)]
          })
        _ -> Err("timeline contains requires a text column")
      end
    TimelineFilter.Exists(target) ->
      let (column, _) = column_sql(target, fields)?
      Ok(TimelinePredicate { sql: "isNotNull(#{column})", parameters: [] })
  end
end

fn keyset_predicate(cursor :: Option<TimelineCursor>,
  name :: String,
  operator :: String) -> List<TimelinePredicate> do
  case cursor do
    None -> []
    Some(key) -> [
      TimelinePredicate {
        sql: "(ts, rec_seq) #{operator} (fromUnixTimestamp64Milli({#{name}_ms:Int64}, 'UTC'), {#{name}_seq:UInt64})",
        parameters: [
          bind("#{name}_ms", "#{key.ts_ms}"),
          bind("#{name}_seq", U64.to_string(key.rec_seq))
        ]
      }
    ]
  end
end

pub fn compile_timeline_page(relation :: ScopedRelation,
  fields :: List<ResolvedReadField>,
  filters :: List<BreakdownFilter>,
  page :: TimelinePage) -> ScopedRelation!String do
  let (column, value, entity_parameters) = case page.identity do
    TimelinePageIdentity.Builtin(TimelineEntity.Actor(value)) -> ("actor", value, [])
    TimelinePageIdentity.Builtin(TimelineEntity.Account(value)) -> ("account", value, [])
    TimelinePageIdentity.Registered(value, actors) ->
      let ids = "[" <> String.join(List.map(actors, U64.to_string), ",") <> "]"
      ("if(has({timeline_actor_events:Array(UInt64)}, event_id), actor, account)",
        value,
        [bind("timeline_actor_events", ids)])
  end
  if value == "" || page.limit < 1 || page.limit > 1000 do
    return Err("Use an entity value and a timeline limit from 1 to 1000.")
  end
  let (direction, operator) = case page.order do
    TimelineOrder.Ascending -> ("ASC", ">")
    TimelineOrder.Descending -> ("DESC", "<")
  end
  let (filter_clause, parameters) = compile_event_filters(filters, fields, "timeline_filter")?
  let keyset = keyset_predicate(page.cursor, "timeline_after", operator)
  let predicate = String.join(["entity_value = #{text_sql("timeline_entity")}"]
      ++ List.map(keyset, fn part -> part.sql end),
    " AND ")
  # Only display columns leave this query. Era fields and entity columns are for filtering.
  let sql = """
SELECT toString(toUnixTimestamp64Milli(ts)) AS ts_ms, toString(rec_seq) AS record_seq,
  toString(event_id) AS event, env, service, release, severity
FROM (
  SELECT ts, rec_seq, event_id, env, service, release, severity, #{column} AS entity_value
  FROM (
#{String.trim(relation.sql)}
  ) AS scoped
  #{filter_clause}
) AS filtered
WHERE #{predicate}
ORDER BY ts #{direction}, rec_seq #{direction}
LIMIT {timeline_limit:UInt64}
"""
  let bindings = relation.parameters
    ++ entity_parameters
    ++ parameters
    ++ List.flat_map(keyset, fn part -> part.parameters end)
    ++ [bind("timeline_entity", text_bytes(value)?), bind("timeline_limit", "#{page.limit + 1}")]
  Ok(%{relation | sql: sql, parameters: bindings})
end

## Pass the caller's authorized event IDs, field eras, visibility snapshot and
## deletion decision. Execute using the returned project and all its bindings.
pub fn compile_entity_timeline(project_id :: Int,
  window :: QueryWindow,
  snapshot :: EventVisibilitySnapshot,
  event_ids :: List<U64>,
  journal :: EventDeletionJournal,
  timeline :: EntityTimeline) -> ScopedRelation!String do
  let relation = compile_relation(project_id,
    window,
    RelationSource.EventRows(snapshot, event_ids),
    journal,
    timeline.fields)?
  if timeline.limit < 1 || timeline.limit > 10000 do
    return Err("timeline limit must be between 1 and 10000")
  end
  if List.length(timeline.filters) > 16 do
    return Err("timeline supports up to 16 filters")
  end
  let ids = List.map(timeline.fields, fn field -> field.field_id end)
  if Set.size(Set.from_list(ids)) != List.length(ids) do
    return Err("timeline field IDs must be unique")
  end
  let (entity_column, entity_value) = case timeline.entity do
    TimelineEntity.Actor(value) -> ("actor", value)
    TimelineEntity.Account(value) -> ("account", value)
  end
  if entity_value == "" do
    return Err("timeline entity value is required")
  end
  let filters = for (index, constraint) in List.enumerate(timeline.filters) do
    compile_filter(index, constraint, timeline.fields)?
  end
  let predicates = filters
    ++ keyset_predicate(timeline.page_after, "timeline_after", ">")
    ++ keyset_predicate(timeline.page_before, "timeline_before", "<")
  let parameters = relation.parameters
    ++ [
      bind("timeline_entity", text_bytes(entity_value)?),
      bind("timeline_limit", "#{timeline.limit}")
    ]
    ++ List.flat_map(predicates, fn predicate -> predicate.parameters end)
  let parameter_bytes = List.reduce(parameters,
    0,
    fn size, parameter -> size
      + String.length(parameter.name)
      + String.length(parameter.value)
      + 2 end)
  if parameter_bytes > 6000 do
    return Err("timeline filters exceed the HTTP parameter budget")
  end
  let fields = for (index, _) in List.enumerate(timeline.fields) do
    ", f#{index}"
  end
  let suffix = String.join(fields, "")
  let entity_match = "#{entity_column} = #{text_sql("timeline_entity")}"
  let where_clause = String.join([entity_match]
      ++ List.map(predicates, fn predicate -> predicate.sql end),
    "\n  AND ")
  let sql = """
SELECT ts, rec_seq, event_id, template_id, env, service, release, severity, actor, account#{suffix}
FROM (
#{String.trim(relation.sql)}
) AS scoped
WHERE #{where_clause}
ORDER BY ts ASC, rec_seq ASC
LIMIT {timeline_limit:UInt64}
"""
  if Bytes.length(Bytes.from_utf8(sql)) > 196608 do
    return Err("timeline exceeds the ClickHouse SQL body budget")
  end
  Ok(%{relation | sql: sql, parameters: parameters})
end
