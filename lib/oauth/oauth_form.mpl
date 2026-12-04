from OauthPolicy import return_input_allowed, return_decoded_allowed

fn encode_byte(byte :: Int) -> String do
  if (byte >= 65 && byte <= 90) || (byte >= 97 && byte <= 122)
    || (byte >= 48 && byte <= 57) || byte == 45 || byte == 46 || byte == 95 || byte == 126 do
    let ascii = " !\"#$%&'()*+,-./0123456789:;<=>?@ABCDEFGHIJKLMNOPQRSTUVWXYZ[\\]^_`abcdefghijklmnopqrstuvwxyz{|}~"
    String.slice(ascii, byte - 32, byte - 31)
  else
    let hex = "0123456789ABCDEF"
    let high = byte / 16
    let low = byte % 16
    "%#{String.slice(hex, high, high + 1)}#{String.slice(hex, low, low + 1)}"
  end
end

pub fn encode_component(value :: String) -> String do
  String.join(List.map(Bytes.to_list(Bytes.from_utf8(value)), encode_byte), "")
end

fn hex_digit(byte :: Int) -> Int do
  if byte >= 48 && byte <= 57 do
    byte - 48
  else if byte >= 65 && byte <= 70 do
    byte - 55
  else if byte >= 97 && byte <= 102 do
    byte - 87
  else
    -1
  end
end

fn decode_into(input :: Bytes, index :: Int, builder :: borrow BytesBuilder, form_plus :: Bool) -> Unit!String do
  if index == Bytes.length(input) do
    return Ok(())
  end
  let byte = Bytes.get(input, index)?
  let (value, next_index) = case byte do
    37 ->
      let high = hex_digit(Bytes.get(input, index + 1)?)
      let low = hex_digit(Bytes.get(input, index + 2)?)
      if high < 0 || low < 0 do
        return Err("invalid percent escape")
      end
      (high * 16 + low, index + 3)
    43 when form_plus -> (32, index + 1)
    _ -> (byte, index + 1)
  end
  case BytesBuilder.write_u8(builder, value) do
    Ok(_) -> decode_into(input, next_index, builder, form_plus)
    Err(_) -> Err("could not decode query byte")
  end
end

fn percent_decode(value :: String, form_plus :: Bool) -> String!String do
  let input = Bytes.from_utf8(value)
  case BytesBuilder.new(Bytes.length(input)) do
    Err(_) -> Err("could not allocate a query decoder")
    Ok(builder) ->
      let decoded = decode_into(input, 0, builder, form_plus)
      let bytes = BytesBuilder.finish(builder)
      decoded?
      case bytes do
        Ok(output) -> Bytes.to_utf8(output)
        Err(_) -> Err("could not finish query decoding")
      end
  end
end

# Request.query at the Bind Mesh pin returns the raw query component.
pub fn decode_query(value :: String) -> String!String do
  percent_decode(value, true)
end

pub fn local_return_path(value :: String) -> String do
  if !return_input_allowed(String.length(value), String.starts_with(value, "/"), !Regex.is_match(~r/[\x00-\x20\x7f-\x{10ffff}\\]/, value)) do
    return "/"
  end
  let path = List.head(String.split(List.head(String.split(value, "?")), "#"))
  case percent_decode(path, false) do
    Ok(decoded) ->
      if !return_decoded_allowed(!String.starts_with(decoded, "//"), !Regex.is_match(~r/[\x00-\x1f\x7f\\%]/, decoded)) do
        "/"
      else
        value
      end
    Err(_) -> "/"
  end
end
