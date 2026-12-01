pub struct EmailContent do
  subject :: String
  body :: String
end

fn ascii_lower(code :: Int) -> Bool do
  code >= 97 && code <= 122
end

fn slot_tail(code :: Int) -> Bool do
  ascii_lower(code) || (code >= 48 && code <= 57) || code == 95
end

fn valid_slot_name(name :: String) -> Bool do
  let bytes = Bytes.from_utf8(name)
  case Bytes.get(bytes, 0) do
    Ok(first) ->
      ascii_lower(first) && List.all(Bytes.to_list(bytes), slot_tail)
    Err(_) -> false
  end
end

fn valid_slot_value(value :: String) -> Bool do
  value != ""
    && !String.contains(value, "\r")
    && !String.contains(value, "\n")
    && !String.contains(value, "\0")
end

fn render_parts(parts :: List<String>,
  slots :: Map<String, String>,
  seen :: Set<String>,
  output :: List<String>) -> Result<String, String> do
  case parts do
    [] ->
      # Every seen name was checked with Map.has_key before insertion.
      # Equal cardinalities therefore imply exact equality of the key sets.
      if Set.size(seen) == Map.size(slots) do
        Ok(String.join(output, ""))
      else
        Err("unexpected template slot")
      end
    part :: rest ->
      case String.split(part, "}}") do
        [name, tail] ->
          if !valid_slot_name(name) || !Map.has_key(slots, name) do
            return Err("invalid or missing template slot")
          end
          let value = Map.get(slots, name)
          if !valid_slot_value(value) do
            return Err("invalid template slot value")
          end
          render_parts(rest,
            slots,
            Set.add(seen, name),
            List.append(List.append(output, value), tail))
        _ -> Err("malformed template slot")
      end
  end
end

pub fn render_template(template :: String,
  slots :: Map<String, String>) -> Result<String, String> do
  case String.split(template, "{{") do
    prefix :: parts ->
      if String.contains(prefix, "}}") do
        Err("stray template slot terminator")
      else
        render_parts(parts, slots, Set.new(), [prefix])
      end
    [] -> Err("empty template")
  end
end

pub fn email_content(rendered :: String) -> Result<EmailContent, String> do
  case String.split(rendered, "\n\n") do
    header :: body_parts ->
      if !String.starts_with(header, "Subject: ") do
        return Err("invalid email template")
      end
      let subject = String.slice(header, 9, String.length(header))
      let body = String.join(body_parts, "\n\n")
      if valid_slot_value(subject) && String.trim(subject) != "" && String.trim(body) != "" do
        Ok(EmailContent { subject: subject, body: body })
      else
        Err("invalid email template")
      end
    [] -> Err("empty email template")
  end
end
