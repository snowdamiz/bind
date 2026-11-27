from ChatToolContract import decode_chat_tool_call
from ChatToolScope import ChatToolScope
from DashboardReferences import DashboardRegistry
from DashboardRegistrySource import read_dashboard_registry
from DashboardValidation import (
  DashboardCompiledQuery, DashboardDataHealth, DashboardExecution, DashboardQueryLimits,
  DashboardResultShape, DashboardValidation
)
from DeletionJournal import DeletionDecision
from EventVisibility import EventDeletionJournal, EventDeletions
from RecordJson import JsonValue
from SaveItem import SaveItemDependencies, SaveItemDraft, SaveItemPreview, prepare_save_item, save_item_model_result

fn number(key :: String, fallback :: Int) -> Int do
  Option.unwrap_or(String.to_int(Env.get(key, "")), fallback)
end

fn lookup(scope :: ChatToolScope, id :: String, deletion :: DeletionDecision) -> Option<SaveItemPreview>!String do
  println("lookup")
  if Env.get("FIXTURE_STORE_ERROR", "") == "1" do return Err("private preview provider error") end
  let path = Env.get("FIXTURE_PREVIEW_FILE", "")
  if path == "" do return Ok(None) end
  let journal :: EventDeletionJournal = deletion.journal
  if deletion.epoch != number("FIXTURE_EXPECT_EPOCH", 0)
    || journal.project_id != scope.project_id do
    panic("unexpected deletion authority")
  end
  case journal.deletions do
    EventDeletions.ExcludeRecords(records) when List.length(records) == deletion.epoch -> ()
    _ -> panic("fixture deletion exclusions were not passed to the preview reader")
  end
  let owner = ChatToolScope {
    project_id: number("FIXTURE_OWNER_PROJECT", scope.project_id),
    org_id: Env.get("FIXTURE_OWNER_ORG", scope.org_id),
    user_id: Env.get("FIXTURE_OWNER_USER", scope.user_id),
    thread_id: Env.get("FIXTURE_OWNER_THREAD", scope.thread_id),
    turn_id: "90000000-0000-4000-8000-000000000001",
    cutoff_ns: scope.cutoff_ns + number("FIXTURE_CUTOFF_OFFSET", -1)
  }
  Ok(Some(SaveItemPreview {
    id: Env.get("FIXTURE_OWNER_PREVIEW", id), scope: owner,
    deletion_epoch: number("FIXTURE_PREVIEW_EPOCH", deletion.epoch),
    item_spec: File.read(path)?
  }))
end

fn race(scope :: ChatToolScope) -> Unit!String do
  let change = Env.get("FIXTURE_RACE_SQL", "")
  if change == "" do return Ok(()) end
  let admin = Pool.open(Env.get("FIXTURE_ADMIN_URL", ""), 1, 1, 2000)?
  let result = Repo.transaction(admin, fn(conn :: borrow PgConn) do
    let _ = Pg.query(conn,
      "SELECT set_config('bind.org_id', $1, true), set_config('bind.project_id', $2, true)",
      [scope.org_id, "#{scope.project_id}"])?
    let _ = Pg.query(conn, change, [])?
    Ok(())
  end)
  Pool.close(admin)
  result
end

fn validate(pool :: PoolHandle, scope :: ChatToolScope, deletion :: DeletionDecision, registry_epoch :: Int) -> DashboardValidation do
  let journal :: EventDeletionJournal = deletion.journal
  DashboardValidation {
    load_registry: fn(project :: Int) do
      if registry_epoch < 1 || project != scope.project_id || journal.project_id != project do
        panic("unexpected registry authority")
      end
      read_dashboard_registry(pool, scope.org_id, project)
    end,
    compile: fn(registry :: DashboardRegistry, _query :: JsonValue, cutoff :: Int) do
      println("compile")
      if cutoff != scope.cutoff_ns || registry.project_id != scope.project_id do
        panic("unexpected validation scope or cutoff")
      end
      if Env.get("FIXTURE_COMPILE_ERROR", "") == "1" do return Err("private SQL detail") end
      Ok(DashboardCompiledQuery {
        project_id: scope.project_id, sql: "private compiled SQL", parameters: [],
        oldest_event_read_ns: Some(cutoff - number("FIXTURE_LOOKBACK_NS", 1)),
        result_shape: DashboardResultShape.AggregateRows
      })
    end,
    execute: fn(_plan :: DashboardCompiledQuery, limits :: DashboardQueryLimits) do
      println("execute #{limits.timeout_ms}")
      if limits.max_rows_read != 500000000 || limits.max_result_rows != 10000 do
        panic("incorrect dashboard query limits")
      end
      race(scope)?
      let mode = Env.get("FIXTURE_DATA", "")
      let row = JsonObject([("orders", JsonNumber("7"))])
      let rows = case mode do
        "empty" -> []
        "oversized" -> for _index in 0..10001 do row end
        _ -> [row]
      end
      Ok(DashboardExecution {
        duration_ms: number("FIXTURE_DURATION", 1300), rows_read: number("FIXTURE_ROWS_READ", 10),
        rows: rows, health: DashboardDataHealth.HasData, group_count: 1
      })
    end
  }
end

fn print_result(result :: SaveItemDraft!String) -> Unit do
  let model = save_item_model_result(result)
  case result do
    Ok(draft) ->
      let head = case draft.expected_head do
        Some(value) -> "#{value}"
        None -> ""
      end
      println(Json.encode(json {
        model: model, snapshot: draft.snapshot, expected_head: head, page_id: draft.page_id,
        section_id: draft.section_id, item_id: draft.item_id, preview_id: draft.preview_id,
        deletion_epoch: draft.deletion_epoch, registry_epoch: draft.registry_epoch,
        turn_id: draft.replay.turn_id, call_index: draft.replay.call_index
      }))
    Err(_) -> println(Json.encode(json { model: model }))
  end
end

fn main() -> Unit do
  let name = Env.get("FIXTURE_TOOL", "save_item")
  case decode_chat_tool_call(name, Env.get("FIXTURE_ARGUMENTS", "")) do
    Err(error) -> println(Json.encode(json { input_error: error.code, path: error.path }))
    Ok(invocation) ->
      let scope = ChatToolScope {
        project_id: number("FIXTURE_PROJECT", 0), org_id: Env.get("FIXTURE_ORG", ""),
        user_id: Env.get("FIXTURE_USER", ""), thread_id: Env.get("FIXTURE_THREAD", ""),
        turn_id: Env.get("FIXTURE_TURN", ""), cutoff_ns: 1800000000000000000
      }
      let pool = case Pool.open(Env.get("FIXTURE_DATABASE_URL", ""), 1, 1, 2000) do
        Ok(pool) -> pool
        Err(reason) -> panic(reason)
      end
      let deps = SaveItemDependencies {
        lookup_preview: lookup,
        validation: fn(scope, deletion, registry_epoch) -> validate(pool, scope, deletion, registry_epoch) end
      }
      let result = prepare_save_item(pool, invocation, scope, number("FIXTURE_CALL_INDEX", 0), deps)
      Pool.close(pool)
      print_result(result)
  end
end
