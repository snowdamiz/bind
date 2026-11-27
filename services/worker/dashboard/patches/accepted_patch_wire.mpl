from PatchDelta import apply_layout_delta, layout_delta, snapshot_digest
from PatchEvidence import PatchBase
from PatchSnapshot import PatchLayout, read_layout, remove_member, same_value, unique, value_text, write_layout
from PatchTypes import max_operations
from PatchWire import close_patch_object, patch_array, patch_object
from RankingQuery import member
from RecordJson import JsonValue, encode_json_value, parse_json_value

pub struct AcceptedDashboardSuggestion do
  snapshot :: String
  changes :: String
end

pub fn provenance_run_id(run :: String) -> String!String do
  if Regex.is_match(~r/\A(?:run_)?[0-9A-Fa-f]{8}(?:-[0-9A-Fa-f]{4}){3}-[0-9A-Fa-f]{12}\z/, run) do
    return Ok("run_" <> String.to_lower(Regex.replace(~r/\Arun_|-/, run, "")))
  end
  if Regex.is_match(~r/\Arun_[0-9A-Za-z]{4,64}\z/, run) do return Ok(run) end
  Err("dashboard patch requires a run ID or dashboard run UUID")
end

fn revision_value(base :: PatchBase) -> JsonValue do
  case base.revision do Some(revision) -> JsonString(revision); None -> JsonNull end
end

fn within_limit(raw :: String, bytes :: Int) -> Bool = Bytes.length(Bytes.from_utf8(raw)) <= bytes

pub fn read_suggestion_base(base :: PatchBase) -> (JsonValue, PatchLayout)!String do
  if base.project_id < 1 || base.project_id > 4294967295 || base.revision == Some("")
    || !within_limit(base.snapshot, 1048576) do
    return Err("invalid dashboard suggestion base")
  end
  let snapshot = parse_json_value(base.snapshot)?
  let layout = read_layout(snapshot)?
  if Option.is_none(base.revision) && List.length(layout.pages) != 0 do
    return Err("a blank revision requires an empty dashboard")
  end
  Ok((snapshot, layout))
end

pub fn write_accepted_patch(base :: PatchBase, snapshot :: JsonValue, original :: PatchLayout,
  updated :: PatchLayout, ops :: List<JsonValue>) -> Json!String do
  let result = write_layout(snapshot, updated)
  let run = provenance_run_id(base.run)?
  let before = snapshot_digest(snapshot)?
  let updated_digest = snapshot_digest(result)?
  if before == updated_digest do return Err("dashboard suggestion has no effect") end
  let stored_ops = JsonArray(ops)
  let result_digest = snapshot_digest(JsonArray([result, stored_ops]))?
  let _ = read_layout(result)?
  let raw_snapshot = encode_json_value(result)?
  if !within_limit(raw_snapshot, 1048576) do return Err("accepted dashboard snapshot exceeds its size limit") end
  let delta = layout_delta(original, updated)?
  let wire = JsonObject([("version", JsonNumber("1")), ("project", JsonNumber("#{base.project_id}")),
    ("run", JsonString(run)), ("base_revision", revision_value(base)), ("base_digest", JsonString(before)),
    ("result_digest", JsonString(result_digest)), ("delta", delta), ("ops", stored_ops)])
  let raw = encode_json_value(wire)?
  let changes = encode_json_value(JsonArray(ops))?
  if !within_limit(raw, 131072) || !within_limit(changes, 32768) do
    return Err("dashboard suggestion exceeds its storage limits")
  end
  Json.parse(raw)
end

fn read_changes(value :: JsonValue) -> String!String do
  let ops = patch_array(value, 1, max_operations())?
  let allowed = ["add_page", "add_section", "add_item", "set_text", "set_option", "replace_item", "move_item",
    "retire_item", "add_note", "set_filter_bar"]
  let indices = for op in ops do
    let fields = patch_object(op)?
    close_patch_object(fields, ["op", "index", "page", "summary"],
      ["section", "item", "candidate_key", "archetype", "rename_to"])?
    if !List.contains(allowed, value_text(op, "op")) do return Err("unknown stored dashboard operation") end
    case member(fields, "index") do
      JsonNumber(raw) ->
        let index = Option.ok_or(String.to_int(raw), "invalid stored dashboard operation index")?
        if index < 0 || index >= max_operations() do return Err("invalid stored dashboard operation index") end
        index
      _ -> return Err("invalid stored dashboard operation index")
    end
  end
  if !unique(indices) do return Err("duplicate stored dashboard operation index") end
  let encoded = encode_json_value(value)?
  if !within_limit(encoded, 32768) do return Err("dashboard suggestion changes exceed their storage limit") end
  Ok(encoded)
end

## Replay only the patch loaded by the server for the editor and the scoped run.
## Pass the returned raw snapshot to full dashboard validation before publishing.
pub fn apply_dashboard_suggestion(base :: PatchBase, stored :: Json) -> AcceptedDashboardSuggestion!String do
  let raw = Json.encode(stored)
  if !within_limit(raw, 131072) do return Err("stored dashboard suggestion exceeds its size limit") end
  let (snapshot, original) = read_suggestion_base(base)?
  let fields = patch_object(parse_json_value(raw)?)?
  close_patch_object(fields, ["version", "project", "run", "base_revision", "base_digest", "result_digest", "delta", "ops"], [])?
  let run = provenance_run_id(base.run)?
  let digest = snapshot_digest(snapshot)?
  if !same_value(member(fields, "version"), JsonNumber("1"))
    || !same_value(member(fields, "project"), JsonNumber("#{base.project_id}"))
    || !same_value(member(fields, "run"), JsonString(run))
    || !same_value(member(fields, "base_revision"), revision_value(base))
    || !same_value(member(fields, "base_digest"), JsonString(digest)) do
    return Err("stored dashboard suggestion does not match this base")
  end
  let updated = apply_layout_delta(original, member(fields, "delta"))?
  let result = write_layout(snapshot, updated)
  let _ = read_layout(result)?
  let ops = member(fields, "ops")
  let applied_digest = snapshot_digest(JsonArray([result, ops]))?
  if !same_value(member(fields, "result_digest"), JsonString(applied_digest)) do
    return Err("stored dashboard suggestion result does not match")
  end
  let changes = read_changes(ops)?
  let items = List.map(updated.items, fn item -> remove_member(item, "validation") end)
  let draft = encode_json_value(write_layout(snapshot, %{updated | items: items}))?
  if !within_limit(draft, 1048576) do return Err("accepted dashboard snapshot exceeds its size limit") end
  Ok(AcceptedDashboardSuggestion { snapshot: draft, changes: changes })
end
