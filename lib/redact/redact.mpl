from Redact.Lexer import (
  Input,
  input,
  byte,
  text,
  starts,
  fixed,
  hex,
  alnum,
  word
)
from Redact.Context import (
  ContextMatch,
  key_detector,
  assignment,
  url_credentials
)
from Redact.Secrets import (
  private_key,
  jwt,
  vendor_token,
  token_prefixes
)
from Redact.Personal import (
  card,
  us_ssn,
  email,
  phone,
  ip
)
from Redact.Heuristics import (
  high_entropy,
  long_digits
)

pub struct Policy do
  cards :: Bool
  ssns :: Bool
  emails :: Bool
  phones :: Bool
  ips :: Bool
  entropy :: Bool
  digits :: Bool
  extra_vendor_prefixes :: List<String>
end

pub struct Redaction do
  # Half-open UTF-8 byte range in the original scalar.
  start :: Int
  stop :: Int
  detector :: String
  replacement :: String
end

pub fn secrets_policy() -> Policy do
  Policy {
    cards: false,
    ssns: false,
    emails: false,
    phones: false,
    ips: false,
    entropy: false,
    digits: false,
    extra_vendor_prefixes: []
  }
end

pub fn ingest_policy() -> Policy do
  Policy {
    cards: true,
    ssns: true,
    emails: true,
    phones: false,
    ips: false,
    entropy: false,
    digits: false,
    extra_vendor_prefixes: []
  }
end

pub fn guard_policy() -> Policy do
  Policy {
    cards: true,
    ssns: true,
    emails: true,
    phones: true,
    ips: true,
    entropy: true,
    digits: true,
    extra_vendor_prefixes: []
  }
end

fn prefix_character(c :: Int) -> Bool do
  word(c) || c == 45
end

fn valid_prefixes(prefixes :: List<String>, index :: Int) -> Bool do
  if index == List.length(prefixes) do
    return true
  end
  let prefix = input(List.get(prefixes, index))
  if !alnum(byte(prefix, 0)) || !fixed(prefix, 1, prefix.size, prefix_character) do
    return false
  end
  valid_prefixes(prefixes, index + 1)
end

pub fn with_vendor_prefixes(policy :: Policy, prefixes :: List<String>) -> Policy!String do
  if !valid_prefixes(prefixes, 0) do
    return Err("invalid vendor token prefix")
  end
  Ok(%{policy | extra_vendor_prefixes: prefixes})
end

fn token(detector :: String) -> String do
  case detector do
    "private_key" -> "<secret:private_key>"
    "jwt" -> "<secret:jwt>"
    "auth_header" -> "<secret:auth_header>"
    "vendor_token" -> "<secret:vendor_token>"
    "kv_secret" -> "<secret:kv_secret>"
    "url_credentials" -> "<secret:url_credentials>"
    "high_entropy" -> "<secret:high_entropy>"
    _ -> "<" <> detector <> ">"
  end
end

fn known_masks() -> List<String> do
  [
    "<secret:private_key>",
    "<secret:jwt>",
    "<secret:auth_header>",
    "<secret:vendor_token>",
    "<secret:kv_secret>",
    "<secret:url_credentials>",
    "<secret:high_entropy>",
    "<secret:field>",
    "<card>",
    "<us_ssn>",
    "<email>",
    "<phone>",
    "<ip>",
    "<long_digits>",
    "<name>",
    "<address>",
    "<free_text>"
  ]
end

fn mask_stop(source :: Input, at :: Int, masks :: List<String>, index :: Int) -> Int do
  if index == List.length(masks) do
    return at
  end
  let mask = List.get(masks, index)
  if starts(source, at, mask) do
    at + String.length(mask)
  else
    mask_stop(source, at, masks, index + 1)
  end
end

fn lower_hex(c :: Int) -> Bool do
  hex(c) && !(c >= 65 && c <= 70)
end

fn tag_stop(source :: Input, at :: Int) -> Int do
  let start = if byte(source, at) == 126 do
    at + 1
  else
    at
  end
  let size = if start == at do
    16
  else
    64
  end
  let stop = start + size
  if byte(source, stop) == 62 && fixed(source, start, stop, lower_hex) do
    stop + 1
  else
    at - 7
  end
end

fn existing_token(source :: Input, at :: Int, masks :: List<String>) -> Int do
  if byte(source, at) != 60 do
    return at
  end
  if starts(source, at, "<email:") || starts(source, at, "<phone:") do
    return tag_stop(source, at + 7)
  end
  mask_stop(source, at, masks, 0)
end

fn span(start :: Int, stop :: Int, detector :: String) -> Redaction do
  Redaction { start: start, stop: stop, detector: detector, replacement: token(detector) }
end

fn contextual(source :: Input, at :: Int, outer_quote :: Int) -> Option<ContextMatch> do
  case assignment(source, at, outer_quote) do
    Some(value)
    None -> url_credentials(source, at)
  end
end

fn text_match(source :: Input,
  at :: Int,
  policy :: Policy,
  prefixes :: List<Input>) -> Option<Redaction> do
  let pem = private_key(source, at)
  if pem > at do
    return Some(span(at, pem, "private_key"))
  end
  let signed = jwt(source, at)
  if signed > at do
    return Some(span(at, signed, "jwt"))
  end
  let vendor = vendor_token(source, at, prefixes)
  let address = if policy.emails do
    email(source, at)
  else
    at
  end
  if vendor > at do
    let stop = if vendor > address do
      vendor
    else
      address
    end
    return Some(span(at, stop, "vendor_token"))
  end
  if address > at do
    return Some(span(at, address, "email"))
  end
  let pan = if policy.cards do
    card(source, at)
  else
    at
  end
  if pan > at do
    return Some(span(at, pan, "card"))
  end
  let ssn = if policy.ssns do
    us_ssn(source, at)
  else
    at
  end
  if ssn > at do
    return Some(span(at, ssn, "us_ssn"))
  end
  let network = if policy.ips do
    ip(source, at)
  else
    at
  end
  if network > at do
    return Some(span(at, network, "ip"))
  end
  let telephone = if policy.phones do
    phone(source, at)
  else
    at
  end
  if telephone > at do
    return Some(span(at, telephone, "phone"))
  end
  None
end

fn context_span(value :: ContextMatch) -> Redaction do
  let replacement = token(value.detector)
  let rendered = if value.quote do
    "\"" <> replacement <> "\""
  else
    replacement
  end
  Redaction {
    start: value.start,
    stop: value.stop,
    detector: value.detector,
    replacement: rendered
  }
end

fn scan(source :: Input,
  at :: Int,
  outer_quote :: Int,
  policy :: Policy,
  prefixes :: List<Input>,
  masks :: List<String>,
  hits :: List<Redaction>) -> List<Redaction> do
  if at >= source.size do
    return hits
  end
  let token_end = existing_token(source, at, masks)
  if token_end > at do
    return scan(source, token_end, outer_quote, policy, prefixes, masks, hits)
  end
  case contextual(source, at, outer_quote) do
    Some(value) ->
      let next = if existing_token(source, value.start, masks) == value.stop do
        hits
      else
        List.append(hits, context_span(value))
      end
      scan(source, value.resume, outer_quote, policy, prefixes, masks, next)
    None ->
      case text_match(source, at, policy, prefixes) do
        Some(value) -> scan(source,
          value.stop,
          outer_quote,
          policy,
          prefixes,
          masks,
          List.append(hits, value))
        None ->
          let c = byte(source, at)
          if outer_quote != 0 && c == 92 && at + 1 < source.size do
            return scan(source, at + 2, outer_quote, policy, prefixes, masks, hits)
          end
          let next_quote = if c == outer_quote do
            0
          else if outer_quote == 0 && c == 34 do
            c
          else
            outer_quote
          end
          scan(source, at + 1, next_quote, policy, prefixes, masks, hits)
      end
  end
end

fn scan_gap(source :: Input,
  at :: Int,
  check_entropy :: Bool,
  check_digits :: Bool,
  masks :: List<String>,
  hits :: List<Redaction>) -> List<Redaction> do
  if at >= source.size do
    return hits
  end
  let token_end = existing_token(source, at, masks)
  if token_end > at do
    return scan_gap(source, token_end, check_entropy, check_digits, masks, hits)
  end
  let opaque = if check_entropy do
    high_entropy(source, at)
  else
    at
  end
  if opaque > at do
    return scan_gap(source,
      opaque,
      check_entropy,
      check_digits,
      masks,
      List.append(hits, span(at, opaque, "high_entropy")))
  end
  let digits = if check_digits do
    long_digits(source, at)
  else
    at
  end
  if digits > at do
    return scan_gap(source,
      digits,
      check_entropy,
      check_digits,
      masks,
      List.append(hits, span(at, digits, "long_digits")))
  end
  scan_gap(source, at + 1, check_entropy, check_digits, masks, hits)
end

# Heuristics run between specific matches so they cannot consume a key or
# URL prefix before its secret value has been located.
fn with_heuristics(source :: Input,
  primary :: List<Redaction>,
  index :: Int,
  cursor :: Int,
  check_entropy :: Bool,
  check_digits :: Bool,
  masks :: List<String>,
  hits :: List<Redaction>) -> List<Redaction> do
  if index == List.length(primary) do
    return scan_gap(source, cursor, check_entropy, check_digits, masks, hits)
  end
  let hit = List.get(primary, index)
  let gap = Input { raw: source.raw, bytes: source.bytes, size: hit.start }
  let found = scan_gap(gap, cursor, check_entropy, check_digits, masks, hits)
  with_heuristics(source,
    primary,
    index + 1,
    hit.stop,
    check_entropy,
    check_digits,
    masks,
    List.append(found, hit))
end

fn scan_value(source :: Input,
  field :: String,
  typed_number :: Bool,
  policy :: Policy) -> List<Redaction> do
  if source.size == 0 do
    return []
  end
  let masks = known_masks()
  let detector = key_detector(field)
  if detector != "" do
    if existing_token(source, 0, masks) == source.size do
      return []
    end
    return [span(0, source.size, detector)]
  end
  let primary = scan(source, 0, 0, policy, token_prefixes(policy.extra_vendor_prefixes), masks, [])
  let check_digits = policy.digits && !typed_number
  if policy.entropy || check_digits do
    with_heuristics(source, primary, 0, 0, policy.entropy, check_digits, masks, [])
  else
    primary
  end
end

pub fn scan_scalar(value :: String,
  field :: String,
  typed_number :: Bool,
  policy :: Policy) -> List<Redaction> do
  # Pass a decoded field name for a structured leaf, or "" for free text.
  # Only a field typed int or float suppresses long_digits.
  scan_value(input(value), field, typed_number, policy)
end

fn render(source :: Input,
  hits :: List<Redaction>,
  index :: Int,
  cursor :: Int,
  parts :: List<String>) -> String!String do
  if index == List.length(hits) do
    let tail = text(source, cursor, source.size)?
    return Ok(String.join(List.append(parts, tail), ""))
  end
  let hit = List.get(hits, index)
  let literal = text(source, cursor, hit.start)?
  let next = List.append(List.append(parts, literal), hit.replacement)
  render(source, hits, index + 1, hit.stop, next)
end

pub fn scrub_scalar(value :: String,
  field :: String,
  typed_number :: Bool,
  policy :: Policy) -> String!String do
  # This helper applies literal masks. Keyed pseudonyms use scan_scalar offsets.
  let source = input(value)
  let hits = scan_value(source, field, typed_number, policy)
  if List.length(hits) == 0 do
    Ok(value)
  else
    render(source, hits, 0, 0, [])
  end
end
