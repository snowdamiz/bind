from RecordJson import JsonValue

fn string_array(strings :: List<String>) -> String do
  "[" <> String.join(List.map(strings, Json.encode_string), ",") <> "]"
end

## A capture must contain exactly one more literal part than arguments.
## Guard before subtracting so the predicate is defined on every Int.
pub fn sdk_arity_matches(part_count :: Int, argument_count :: Int) -> Bool do
  if part_count > 0 do
    argument_count == part_count - 1
  else
    false
  end
end

# Mesh Int multiplication wraps at 64 bits. FNV-1a XORs just the low byte.
fn xor_byte(left :: Int, right :: Int, weight :: Int) -> Int do
  if left == 0 || right == 0 do
    return (left + right) * weight
  end
  ((left + right) % 2) * weight + xor_byte(left / 2, right / 2, weight * 2)
end

fn hex_word(value :: Int, digits :: Int, suffix :: String) -> String do
  if digits == 0 do
    return suffix
  end
  let digit = value % 16
  hex_word(value / 16, digits - 1, String.slice("0123456789abcdef", digit, digit + 1) <> suffix)
end

## The section 4 skeleton hash: FNV-1a 64 over the UTF-8 JSON literal array.
pub fn sdk_literal_hash(strings :: List<String>) -> String do
  let bytes = Bytes.to_list(Bytes.from_utf8(string_array(strings)))
  let hash = List.reduce(bytes,
    -3750763034362895579,
    fn(state, byte) do
      let low = (state % 256 + 256) % 256
      let mixed = state - low + xor_byte(low, byte, 1)
      mixed * 1099511628211
    end)
  let base = 4294967296
  let low = (hash % base + base) % base
  let high = ((hash - low) / base + base) % base
  hex_word(high, 8, hex_word(low, 8, ""))
end

fn compare_keys(a :: String, b :: String) -> Int do
  if a < b do
    -1
  else if a == b do
    0
  else
    1
  end
end

fn object_paths(members :: List<(String, JsonValue)>, parent :: List<String>) -> List<String> do
  let values = Map.from_list(members)
  let sorted = List.sort(Map.keys(values), compare_keys)
  let paths = for key in sorted do
    let path = parent ++ [key]
    let own = [string_array(path)]
    let children = case Map.get(values, key) do
      JsonObject(nested) -> object_paths(nested, path)
      _ -> []
    end
    own ++ children
  end
  List.flatten(paths)
end

## SHA-256 of the lexically ordered JSON array of object member paths.
## Each path is a JSON array of components. Arrays in the body are leaves.
pub fn object_shape_signature(members :: List<(String, JsonValue)>) -> String do
  let paths = "[" <> String.join(object_paths(members, []), ",") <> "]"
  Crypto.sha256_hex(Bytes.from_utf8(paths))
end
