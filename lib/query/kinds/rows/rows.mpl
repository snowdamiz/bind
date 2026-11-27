from EventVisibility import EventVisibilitySnapshot, EventDeletionJournal
from Events import ClickHouseEventReader
from Logs import ClickHouseLogReader, scoped_log_request
from QueryRelation import (
  QueryWindow,
  RelationSource,
  ResolvedReadField,
  ReadFieldType,
  QueryParameter,
  compile_relation
)

pub struct RowsScope do
  project_id :: Int
  window :: QueryWindow
  visibility :: EventVisibilitySnapshot
  event_ids :: List<U64>
  journal :: EventDeletionJournal
end

pub type RowsColumn do
  Template
  Env
  Service
  Release
  Severity
  Actor
  Account
end

pub struct RowsCursor do
  ts_ns :: Int
  rec_seq :: U64
end

pub struct RowsQuery do
  columns :: List<RowsColumn>
  fields :: List<ResolvedReadField>
  limit :: Int
  page_after :: Option<RowsCursor>
end

pub type RowsColumnValue do
  TemplateValue(U64)
  EnvValue(String)
  ServiceValue(String)
  ReleaseValue(String)
  SeverityValue(Int)
  ActorValue(String)
  AccountValue(String)
end

pub type RowsValue do
  TextValue(String)
  IntegerValue(Int)
  FloatValue(Float)
  BoolValue(Bool)
  TimestampMillis(Int)
  JsonText(String)
end

pub struct RowsField do
  alias_name :: String
  field_id :: String
  value :: Option<RowsValue>
end

pub struct EventRow do
  cursor :: RowsCursor
  event_id :: U64
  columns :: List<RowsColumnValue>
  fields :: List<RowsField>
end

pub struct RowsPage do
  rows :: List<EventRow>
  next_cursor :: Option<RowsCursor>
end

pub struct RowsStatement do
  project_id :: Int
  sql :: String
  parameters :: List<QueryParameter>
end

fn column_name(column :: RowsColumn) -> String do
  case column do
    RowsColumn.Template -> "template_id"
    RowsColumn.Env -> "env"
    RowsColumn.Service -> "service"
    RowsColumn.Release -> "release"
    RowsColumn.Severity -> "severity"
    RowsColumn.Actor -> "actor"
    RowsColumn.Account -> "account"
  end
end

fn column_projection(column :: RowsColumn) -> String do
  case column do
    RowsColumn.Template -> "toString(r.template_id) AS template_id"
    _ ->
      let name = column_name(column)
      "r.#{name} AS #{name}"
  end
end

fn field_projection(index :: Int, field :: ResolvedReadField) -> String do
  let expression = case field.field_type do
    ReadFieldType.IntegerField -> "toString(r.f#{index})"
    ReadFieldType.TimestampField -> "toString(toUnixTimestamp64Milli(r.f#{index}))"
    _ -> "r.f#{index}"
  end
  "#{expression} AS f#{index}"
end

fn cursor_predicate(window :: QueryWindow, page_after :: Option<RowsCursor>) -> (String, List<QueryParameter>)!String do
  case page_after do
    None -> Ok(("", []))
    Some(cursor) ->
      if cursor.ts_ns < window.from_ns || cursor.ts_ns >= window.until_ns || cursor.ts_ns % 1000000 != 0 do
        return Err("rows cursor requires a millisecond-aligned timestamp in the query window")
      end
      Ok((
        "\nWHERE (r.ts, r.rec_seq) < (fromUnixTimestamp64Milli({rows_after_ms:Int64}, 'UTC'), {rows_after_seq:UInt64})",
        [
          QueryParameter { name: "param_rows_after_ms", value: "#{cursor.ts_ns / 1000000}" },
          QueryParameter { name: "param_rows_after_seq", value: U64.to_string(cursor.rec_seq) }
        ]
      ))
  end
end

## Compile an event page from the authorized registry and visibility inputs.
pub fn compile_rows(scope :: RowsScope, query :: RowsQuery) -> RowsStatement!String do
  if query.limit < 1 || query.limit > 200 do
    return Err("rows page limit must be between 1 and 200")
  end
  let names = List.map(query.columns, column_name)
  if Set.size(Set.from_list(names)) != List.length(names) do
    return Err("rows columns must be distinct")
  end
  let relation = compile_relation(scope.project_id,
    scope.window,
    RelationSource.EventRows(scope.visibility, scope.event_ids),
    scope.journal,
    query.fields)?
  let (where_clause, cursor_parameters) = cursor_predicate(scope.window, query.page_after)?
  let fields = for (index, field) in List.enumerate(query.fields) do
    field_projection(index, field)
  end
  let selected = [
    "toString(toUnixTimestamp64Nano(r.ts)) AS ts_ns",
    "toString(r.rec_seq) AS rec_seq",
    "toString(r.event_id) AS event_id"
  ] ++ List.map(query.columns, column_projection) ++ fields
  let sql = """
SELECT #{String.join(selected, ", ")}
FROM (
#{String.trim(relation.sql)}
) AS r#{where_clause}
ORDER BY r.ts DESC, r.rec_seq DESC
LIMIT {rows_fetch_limit:UInt64}
FORMAT JSON
"""
  if Bytes.length(Bytes.from_utf8(sql)) > 196608 do
    return Err("rows query exceeds the ClickHouse SQL body budget")
  end
  Ok(RowsStatement {
    project_id: relation.project_id,
    sql: sql,
    parameters: relation.parameters ++ cursor_parameters ++ [
      QueryParameter { name: "param_rows_fetch_limit", value: "#{query.limit + 1}" }
    ]
  })
end

fn decode_int(value :: Json) -> Int!String do
  let text = Json.as_string(value)?
  Option.ok_or(String.to_int(text), "invalid signed 64-bit rows value")
end

fn decode_u64(value :: Json) -> U64!String do
  U64.parse(Json.as_string(value)?)
end

fn decode_column(row :: Json, column :: RowsColumn) -> RowsColumnValue!String do
  let value = Json.object_get(row, column_name(column))?
  case column do
    RowsColumn.Template -> Ok(TemplateValue(decode_u64(value)?))
    RowsColumn.Env -> Ok(EnvValue(Json.as_string(value)?))
    RowsColumn.Service -> Ok(ServiceValue(Json.as_string(value)?))
    RowsColumn.Release -> Ok(ReleaseValue(Json.as_string(value)?))
    RowsColumn.Severity -> Ok(SeverityValue(Json.as_int(value)?))
    RowsColumn.Actor -> Ok(ActorValue(Json.as_string(value)?))
    RowsColumn.Account -> Ok(AccountValue(Json.as_string(value)?))
  end
end

fn decode_value(value :: Json, field_type :: ReadFieldType) -> RowsValue!String do
  case field_type do
    ReadFieldType.TextField -> Ok(TextValue(Json.as_string(value)?))
    ReadFieldType.IntegerField -> Ok(IntegerValue(decode_int(value)?))
    ReadFieldType.FloatField -> Ok(FloatValue(Json.as_float(value)?))
    ReadFieldType.BoolField -> Ok(BoolValue(Json.as_bool(value)?))
    ReadFieldType.TimestampField -> Ok(TimestampMillis(decode_int(value)?))
    ReadFieldType.JsonField -> Ok(JsonText(Json.as_string(value)?))
  end
end

fn decode_row(row :: Json, query :: RowsQuery) -> EventRow!String do
  let cursor = RowsCursor {
    ts_ns: decode_int(Json.object_get(row, "ts_ns")?)?,
    rec_seq: decode_u64(Json.object_get(row, "rec_seq")?)?
  }
  let columns = for column in query.columns do
    decode_column(row, column)?
  end
  let fields = for (index, field) in List.enumerate(query.fields) do
    let alias_name = "f#{index}"
    let cell = Json.object_get(row, alias_name)?
    let value = if Json.is_null(cell) do None else Some(decode_value(cell, field.field_type)?) end
    RowsField { alias_name: alias_name, field_id: field.field_id, value: value }
  end
  Ok(EventRow {
    cursor: cursor,
    event_id: decode_u64(Json.object_get(row, "event_id")?)?,
    columns: columns,
    fields: fields
  })
end

fn decode_page(body :: String, query :: RowsQuery) -> RowsPage!String do
  let response = Json.parse(body)?
  let data = Json.object_get(response, "data")?
  let count = Json.array_length(data)?
  if count > query.limit + 1 || Json.as_int(Json.object_get(response, "rows")?)? != count do
    return Err("unexpected ClickHouse rows result size")
  end
  let returned = if count > query.limit do query.limit else count end
  let rows = for index in 0..returned do
    decode_row(Json.array_get(data, index)?, query)?
  end
  let next_cursor = if count > query.limit do Some(List.last(rows).cursor) else None end
  Ok(RowsPage { rows: rows, next_cursor: next_cursor })
end

## Run the compiler's statement with the dashboard read-role login.
pub fn read_rows(reader :: ClickHouseEventReader, scope :: RowsScope, query :: RowsQuery) -> RowsPage!String do
  if String.contains(reader.endpoint, "?") || String.contains(reader.endpoint, "#") do
    return Err("ClickHouse endpoint must have no query string or fragment")
  end
  let statement = compile_rows(scope, query)?
  let config = ClickHouseLogReader { endpoint: reader.endpoint, user: reader.user, password: reader.password }
  let request = List.reduce(statement.parameters,
    scoped_log_request(config, statement.project_id, 17000, 8_388_608),
    fn handle, parameter -> Http.query(handle, parameter.name, parameter.value) end)
  case Http.send(Http.body(request, statement.sql)) do
    Ok(response) when response.status == 200 ->
      Result.map_err(decode_page(response.body, query), fn _ -> "invalid ClickHouse rows response" end)
    Ok(response) -> Err("ClickHouse rows read failed: HTTP #{response.status}")
    Err(_) -> Err("ClickHouse rows transport failed")
  end
end
