from QueryRelation import ReadFieldType

pub type EntityColumn do
  ActorColumn
  AccountColumn
end deriving(Eq)

pub type FieldSlot do
  NumberedSlot(Int)
  OverflowSlot
  EntitySlot(EntityColumn)
end deriving(Eq)

pub struct EraField do
  id :: String
  slot :: FieldSlot
  entity :: String
  retired :: Bool
end

pub struct StorageEra do
  event :: String
  template :: U64
  version :: Int
  fields :: List<EraField>
end

struct EraRow do
  event :: String
  template_id :: String
  template_storage_id :: String
  version :: Int
  bindings :: String
  declarations :: String
  verified :: Bool
end deriving(Row)

pub fn field_type(kind :: String) -> ReadFieldType!String do
  case kind do
    "string" -> Ok(ReadFieldType.TextField)
    "enum" -> Ok(ReadFieldType.TextField)
    "int" -> Ok(ReadFieldType.IntegerField)
    "float" -> Ok(ReadFieldType.FloatField)
    "bool" -> Ok(ReadFieldType.BoolField)
    "timestamp" -> Ok(ReadFieldType.TimestampField)
    "json" -> Ok(ReadFieldType.JsonField)
    _ -> Err("unknown registry field type")
  end
end

fn field_slot(value :: String, kind :: String, entity :: String) -> FieldSlot!String do
  if value == "extra" do
    return Ok(OverflowSlot)
  end
  if kind == "string" && entity != "" do
    case value do
      "actor" -> return Ok(EntitySlot(ActorColumn))
      "account" -> return Ok(EntitySlot(AccountColumn))
      _ -> ()
    end
  end
  let (prefix, maximum) = case field_type(kind)? do
    ReadFieldType.TextField -> ("s", 24)
    ReadFieldType.IntegerField -> ("i", 12)
    ReadFieldType.FloatField -> ("f", 12)
    ReadFieldType.BoolField -> ("b", 4)
    ReadFieldType.TimestampField -> ("t", 4)
    ReadFieldType.JsonField -> return Err("JSON fields require overflow storage")
  end
  if !Regex.is_match(~r/\A[sifbt][0-9]{2}\z/, value) || !String.starts_with(value, prefix) do
    return Err("invalid registry storage slot for " <> kind)
  end
  let index = Option.ok_or(String.to_int(String.slice(value, 1, 3)), "invalid numbered slot")?
  if index < 1 || index > maximum do
    return Err("invalid registry storage slot for " <> kind)
  end
  Ok(NumberedSlot(index))
end

fn string_member(object :: Json, member :: String) -> String!String do
  Json.as_string(Json.object_get(object, member)?)
end

fn decode_era(row :: EraRow) -> StorageEra!String do
  let label = "#{row.template_id}/#{row.version}"
  if !row.verified do
    return Err("incomplete or ambiguous Storage v1 metadata for " <> label)
  end
  let bindings = Json.parse(row.bindings)?
  let declarations = Json.parse(row.declarations)?
  let size = Json.array_length(declarations)?
  if Json.array_length(bindings)? != size do
    return Err("incomplete field bindings for " <> label)
  end
  let fields = for index in 0..size do
    let declaration = Json.array_get(declarations, index)?
    let binding = Json.array_get(bindings, index)?
    let id = string_member(declaration, "id")?
    let kind = string_member(declaration, "type")?
    if string_member(declaration, "registered_type")? != kind
      || string_member(binding, "field_id")? != id
      || string_member(binding, "type")? != kind do
      return Err("storage field differs from its parser or event registry for " <> label)
    end
    let entity = string_member(declaration, "entity")?
    let retired = Json.as_bool(Json.object_get(declaration, "retired")?)?
    let raw_slot = string_member(binding, "slot")?
    (raw_slot, EraField { id: id, entity: entity, retired: retired, slot: field_slot(raw_slot, kind, entity)? })
  end
  let ids = List.map(fields, fn ((_, field)) -> field.id end)
  let slots = List.filter(List.map(fields, fn ((slot, _)) -> slot end), fn slot -> slot != "extra" end)
  if Set.size(Set.from_list(ids)) != size || Set.size(Set.from_list(slots)) != List.length(slots) do
    return Err("ambiguous field bindings for " <> label)
  end
  Ok(StorageEra {
    event: row.event,
    template: U64.parse(row.template_storage_id)?,
    version: row.version,
    fields: List.map(fields, fn ((_, field)) -> field end)
  })
end

# Declarations establish absence and ownership. The slot comes from the
# immutable bundle for the exact parser, including versions no longer live.
# Snapshot copies may update PII but must agree on the physical bindings.
pub fn storage_eras(conn :: borrow PgConn, project :: String, events :: String) -> List<StorageEra>!String do
  let rows = Pg.query(conn, """
    WITH eras AS MATERIALIZED (
      SELECT p.*, t.storage_id AS template_storage_id, e.storage_id AS event_storage_id,
        to_jsonb(coalesce(p.spec_source, p.spec::text)) AS source, l.published_snapshot_version AS receipt,
        (NOT (receipt.bundle ? 'storage') AND receipt.bundle->'specs' @>
          jsonb_build_array(coalesce(p.spec_source, p.spec::text))) IS TRUE AS legacy_receipt
      FROM public.registry_parser_specs p
      JOIN public.registry_templates t
        ON (t.project_id, t.id, t.event_type_id) = (p.project_id, p.template_id, p.event_type_id)
      JOIN public.registry_event_types e ON (e.project_id, e.id) = (p.project_id, p.event_type_id)
      LEFT JOIN public.registry_live_versions l
        ON (l.project_id, l.template_id, l.parser_version) = (p.project_id, p.template_id, p.version)
      LEFT JOIN public.registry_project_snapshots receipt
        ON (receipt.project_id, receipt.snapshot_version) = (p.project_id, l.published_snapshot_version)
      WHERE p.project_id = $1::bigint AND p.event_type_id IN (SELECT jsonb_array_elements_text($2::jsonb))
      ORDER BY p.template_id, p.version LIMIT 1025
    ), snapshots AS (
      SELECT snapshot_version, bundle->'specs' AS sources, bundle #> '{storage,version}' AS format,
        bundle #> '{storage,parsers}' AS parsers
      FROM public.registry_project_snapshots
      WHERE project_id = $1::bigint AND bundle ? 'storage'
    ), copies AS (
      SELECT e.template_id, e.version, s.snapshot_version, e.receipt,
        (s.format = '1'::jsonb AND pair.source = e.source
          AND pair.parser->'template_id' = to_jsonb(e.template_id)
          AND pair.parser->'parser_version' = to_jsonb(e.version)
          AND pair.parser->'event_type_id' = to_jsonb(e.event_type_id)
          AND pair.parser->'template_storage_id' = to_jsonb(e.template_storage_id::text)
          AND pair.parser->'event_type_storage_id' = to_jsonb(e.event_storage_id::text)
          AND jsonb_typeof(pair.parser->'fields') = 'array'
          AND slots.valid) IS TRUE AS valid,
        slots.bindings
      FROM snapshots s
      CROSS JOIN LATERAL ROWS FROM (
        jsonb_array_elements(CASE WHEN jsonb_typeof(s.sources) = 'array' THEN s.sources END),
        jsonb_array_elements(CASE WHEN jsonb_typeof(s.parsers) = 'array' THEN s.parsers END)
      ) AS pair(source, parser)
      JOIN eras e ON pair.source = e.source OR
        (pair.parser->>'template_id', pair.parser->>'parser_version') = (e.template_id, e.version::text)
      CROSS JOIN LATERAL (
        SELECT coalesce(jsonb_agg(CASE WHEN jsonb_typeof(field) = 'object' THEN field - 'pii' END
          ORDER BY ord), '[]'::jsonb) AS bindings,
          coalesce(bool_and((field->>'pii' IN ('none', 'pseudonymous_id', 'email', 'phone',
            'ip', 'name', 'address', 'secret', 'free_text')) IS TRUE), true) AS valid
        FROM jsonb_array_elements(CASE WHEN jsonb_typeof(pair.parser->'fields') = 'array'
          THEN pair.parser->'fields' END) WITH ORDINALITY AS f(field, ord)
      ) slots
    ), history AS (
      SELECT template_id, version, min(bindings::text) AS bindings,
        bool_and(valid) AND count(*) = count(DISTINCT snapshot_version)
          AND count(DISTINCT bindings) = 1 AS verified,
        bool_or(snapshot_version = receipt) AS has_receipt
      FROM copies GROUP BY template_id, version
    )
    SELECT e.event_type_id AS event, e.template_id, e.template_storage_id::text, e.version,
      coalesce(h.bindings, '[]') AS bindings,
      (h.verified AND (e.receipt IS NULL OR e.legacy_receipt OR h.has_receipt)) IS TRUE AS verified,
      (
        SELECT coalesce(jsonb_agg(jsonb_build_object('id', field->'id', 'type', field->'type',
          'registered_type', r.field_type, 'entity', coalesce(r.entity_id, ''),
          'retired', r.retired_at IS NOT NULL) ORDER BY ord), '[]'::jsonb)::text
        FROM jsonb_array_elements(e.spec->'fields') WITH ORDINALITY AS f(field, ord)
        LEFT JOIN public.registry_fields r
          ON (r.project_id, r.event_type_id, r.id) = (e.project_id, e.event_type_id, field->>'id')
      ) AS declarations
    FROM eras e LEFT JOIN history h ON (h.template_id, h.version) = (e.template_id, e.version)
    ORDER BY e.template_id, e.version
    """, [project, events])?
  if List.length(rows) > 1024 do
    return Err("query catalog exceeds 1024 parser eras")
  end
  let eras = for row in rows do
    decode_era(EraRow.from_row(row)?)?
  end
  Ok(eras)
end
