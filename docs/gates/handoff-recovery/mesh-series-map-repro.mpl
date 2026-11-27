type FieldType do
  TextField
  IntegerField
  FloatField
end

struct Field do
  id :: String
  field_type :: FieldType
end

fn lookup(fields :: Map<String, FieldType>) -> FieldType!String do
  Ok(Map.get(fields, "price"))
end

fn main() do
  let fields = [Field { id: "price", field_type: FieldType.IntegerField }]
  let types = Map.from_list(List.map(fields, fn field -> (field.id, field.field_type) end))
  case lookup(types) do
    Ok(FieldType.IntegerField) -> println("integer")
    _ -> Process.exit(1)
  end
end
