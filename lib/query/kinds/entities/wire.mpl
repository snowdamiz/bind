from RecordJson import JsonValue

# Keep ClickHouse's exact numeric lexemes when the result crosses a JSON boundary.
pub fn ranked_entity_wire_row(row :: JsonValue) -> JsonValue do
  case row do
    JsonObject(fields) ->
      JsonObject(for (name, value) in fields do
        case value do
          JsonNumber(number) ->
            if Regex.is_match(~r/\Ap?m[0-9]+\z/, name) do
              (name, JsonString(number))
            else
              (name, value)
            end
          _ -> (name, value)
        end
      end)
    _ -> row
  end
end
