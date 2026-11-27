from Catalog.QueryCatalog import CatalogField, CatalogFieldEra, QueryCatalog
from Catalog.StorageHistory import EntityColumn, FieldSlot
from EventVisibility import EventDeletionJournal, EventDeletions, EventIdentity, EventVisibilitySnapshot, PublishedEventMember
from LogicalSql.LogicalSql import run_logical_sql
from LogicalSql.Prelude import LogicalEventName, LogicalFieldName, LogicalSqlScope
from Logs import ClickHouseLogReader
from QueryRelation import QueryWindow, ReadFieldType

fn u(n :: Int) -> U64 do
  case U64.parse("#{n}") do
    Ok(value) -> value
    Err(message) -> panic(message)
  end
end

fn era(version :: Int, slot :: FieldSlot) -> CatalogFieldEra do
  CatalogFieldEra { template_id: u(71), parser_version: version, slot: slot }
end

fn scope(base :: Int, project :: Int, mode :: String) -> LogicalSqlScope do
  let fields = [
    CatalogField { id: "fld_amount", event_id: u(21), kind: ReadFieldType.IntegerField,
      eras: [era(1, FieldSlot.NumberedSlot(1)), era(2, FieldSlot.OverflowSlot)] },
    CatalogField { id: "fld_person", event_id: u(21), kind: ReadFieldType.TextField,
      eras: [era(1, FieldSlot.EntitySlot(EntityColumn.ActorColumn)), era(2, FieldSlot.NumberedSlot(1))] }
  ]
  let events = [
    LogicalEventName { id: "evt_Paid", storage_id: u(21), name: "Order Paid",
      fields: [LogicalFieldName { id: "fld_amount", name: "amount" },
        LogicalFieldName { id: "fld_person", name: "person" }] },
    LogicalEventName { id: "evt_AAAA", storage_id: u(22), name: "Job Done", fields: [] },
    LogicalEventName { id: "evt_BBBB", storage_id: u(23), name: "Job-Done", fields: [] }
  ]
  let prior = EventIdentity { template_id: u(71), parser_version: 1, generation: 0, rec_seq: u(2) }
  let current = %{prior | parser_version: 2, generation: 7}
  let deletions = if mode == "deleted" do
    EventDeletions.ProjectDeleted
  else
    EventDeletions.ExcludeRecords([u(9)])
  end
  let journal_project = if mode == "foreign-journal" do project + 1 else project end
  LogicalSqlScope {
    catalog: QueryCatalog { project_id: project, event_ids: [u(21), u(22), u(23)],
      templates: [], fields: fields, entities: [] },
    events: events,
    window: QueryWindow { from_ns: base * 1000000 + 1, until_ns: (base + 2000) * 1000000 + 1 },
    visibility: EventVisibilitySnapshot { project_id: project, pending: [8],
      published: [PublishedEventMember { current: current, prior: Some(prior) }], dirty: [] },
    journal: EventDeletionJournal { project_id: journal_project, deletions: deletions }
  }
end

fn main() do
  let endpoint = Env.get("FIXTURE_CH", "")
  let password = Env.get("FIXTURE_PASSWORD", "")
  let mode = Env.get("FIXTURE_MODE", "")
  let query = Env.get("FIXTURE_SQL", "")
  let project = Option.unwrap_or(String.to_int(Env.get("FIXTURE_PROJECT", "")), 1)
  let base = Option.unwrap_or(String.to_int(Env.get("FIXTURE_BASE", "")), 0)
  let reader = ClickHouseLogReader { endpoint: endpoint, user: "bind_chat", password: password }
  case run_logical_sql(reader, scope(base, project, mode), query) do
    Ok(result) -> println(Json.encode(result))
    Err(reason) ->
      println(reason)
      Process.exit(1)
  end
end
