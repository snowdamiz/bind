from Redact.Lexer import (
  Input,
  byte,
  alpha,
  alnum,
  digit,
  hex,
  word,
  fixed,
  run
)

fn email_char(c :: Int) -> Bool do
  alnum(c)
    || c == 33
    || c == 35
    || c == 36
    || c == 37
    || c == 38
    || c == 39
    || c == 42
    || c == 43
    || c == 45
    || c == 46
    || c == 63
    || c == 94
    || c == 95
    || c == 96
    || c == 126
end

fn local_end(source :: Input, at :: Int, previous_dot :: Bool) -> Int do
  let c = byte(source, at)
  if !email_char(c) || (c == 46 && previous_dot) do
    at
  else
    local_end(source, at + 1, c == 46)
  end
end

fn host_char(c :: Int) -> Bool do
  alnum(c) || c == 45
end

fn domain_end(source :: Input, at :: Int, labels :: Int) -> Int do
  if !alnum(byte(source, at)) do
    return -1
  end
  let stop = run(source, at + 1, host_char)
  if byte(source, stop - 1) == 45 || byte(source, stop) == 95 do
    return -1
  end
  if byte(source, stop) == 46 && alnum(byte(source, stop + 1)) do
    domain_end(source, stop + 1, labels + 1)
  else if labels > 0 do
    stop
  else
    -1
  end
end

pub fn email(source :: Input, at :: Int) -> Int do
  let c = byte(source, at)
  if c == 46 || !email_char(c) || email_char(byte(source, at - 1)) do
    return at
  end
  let divider = local_end(source, at + 1, false)
  if byte(source, divider) != 64 || byte(source, divider - 1) == 46 do
    return at
  end
  let end_address = domain_end(source, divider + 1, 0)
  if end_address > at do
    end_address
  else
    at
  end
end

fn luhn(source :: Input, at :: Int, start :: Int, doubled :: Bool, sum :: Int) -> Bool do
  if at < start do
    return sum % 10 == 0
  end
  let c = byte(source, at)
  if !digit(c) do
    return luhn(source, at - 1, start, doubled, sum)
  end
  let value = c - 48
  let adjusted = if doubled && value >= 5 do
    value * 2 - 9
  else if doubled do
    value * 2
  else
    value
  end
  luhn(source, at - 1, start, !doubled, sum + adjusted)
end

fn number_end(source :: Input, at :: Int) -> Bool do
  let c = byte(source, at)
  !word(c) && !(c == 46 && digit(byte(source, at + 1)))
end

fn grouped_card(source :: Input,
  start :: Int,
  at :: Int,
  digits :: Int,
  separator :: Int,
  best :: Int) -> Int do
  let c = byte(source, at)
  if digits > 19 do
    return best
  end
  if digit(c) do
    return grouped_card(source, start, at + 1, digits + 1, separator, best)
  end
  let found = if digits >= 13 && number_end(source, at) && luhn(source, at - 1, start, false, 0) do
    at
  else
    best
  end
  if c == separator && digit(byte(source, at + 1)) do
    grouped_card(source, start, at + 1, digits, separator, found)
  else
    found
  end
end

pub fn card(source :: Input, at :: Int) -> Int do
  if !digit(byte(source, at))
    || word(byte(source, at - 1))
    || (byte(source, at - 1) == 46 && digit(byte(source, at - 2))) do
    return at
  end
  let first = run(source, at + 1, digit)
  let total = first - at
  if total >= 13 do
    if total <= 19 && number_end(source, first) && luhn(source, first - 1, at, false, 0) do
      return first
    end
    return at
  end
  let separator = byte(source, first)
  if (separator == 32 || separator == 45) && digit(byte(source, first + 1)) do
    grouped_card(source, at, first + 1, total, separator, at)
  else
    at
  end
end

pub fn us_ssn(source :: Input, at :: Int) -> Int do
  let separator = byte(source, at + 3)
  if word(byte(source, at - 1))
    || (separator != 45 && separator != 32)
    || byte(source, at + 6) != separator do
    return at
  end
  if fixed(source, at, at + 3, digit)
    && fixed(source, at + 4, at + 6, digit)
    && fixed(source, at + 7, at + 11, digit)
    && number_end(source, at + 11) do
    at + 11
  else
    at
  end
end

fn phone_separator(c :: Int) -> Bool do
  c == 32 || c == 45 || c == 46
end

fn national_phone(source :: Input, at :: Int) -> Int do
  let parenthesized = byte(source, at) == 40
  let area = if parenthesized do
    at + 1
  else
    at
  end
  let end_area = area + 3
  if byte(source, area) < 50 || !fixed(source, area, end_area, digit) do
    return at
  end
  if parenthesized && byte(source, end_area) != 41 do
    return at
  end
  let divider = if parenthesized do
    end_area + 1
  else
    end_area
  end
  let separator = byte(source, divider)
  let exchange = if phone_separator(separator) do
    divider + 1
  else
    divider
  end
  if byte(source, exchange) < 50 || !fixed(source, exchange, exchange + 3, digit) do
    return at
  end
  let after_exchange = exchange + 3
  let subscriber = if phone_separator(byte(source, after_exchange)) do
    after_exchange + 1
  else
    after_exchange
  end
  let stop = subscriber + 4
  if fixed(source, subscriber, stop, digit) && number_end(source, stop) do
    stop
  else
    at
  end
end

pub fn phone(source :: Input, at :: Int) -> Int do
  if word(byte(source, at - 1)) do
    return at
  end
  let c = byte(source, at)
  if c == 43 && byte(source, at + 1) >= 49 && digit(byte(source, at + 1)) do
    let stop = run(source, at + 2, digit)
    if byte(source, at + 1) == 49 && phone_separator(byte(source, at + 2)) do
      let national = national_phone(source, at + 3)
      if national > at + 3 do
        return national
      end
    end
    if stop - at >= 3 && stop - at <= 16 && number_end(source, stop) do
      return stop
    end
  else if c == 49 && phone_separator(byte(source, at + 1)) do
    let national = national_phone(source, at + 2)
    if national > at + 2 do
      return national
    end
  end
  national_phone(source, at)
end

fn octet_end(source :: Input, at :: Int, stop :: Int, value :: Int) -> Int do
  let c = byte(source, stop)
  if !digit(c) do
    return stop
  end
  if stop == at + 3 || (stop > at && byte(source, at) == 48) || value * 10 + c - 48 > 255 do
    return -1
  end
  octet_end(source, at, stop + 1, value * 10 + c - 48)
end

fn ipv4_end(source :: Input, at :: Int, octets :: Int) -> Int do
  let stop = octet_end(source, at, at, 0)
  if stop <= at do
    return -1
  end
  if octets == 4 do
    if number_end(source, stop) do
      stop
    else
      -1
    end
  else if byte(source, stop) == 46 do
    ipv4_end(source, stop + 1, octets + 1)
  else
    -1
  end
end

fn h16_end(source :: Input, at :: Int, limit :: Int) -> Int do
  if at < limit && hex(byte(source, at)) do
    h16_end(source, at + 1, limit)
  else
    at
  end
end

fn ipv6_size(groups :: Int, compressed :: Bool) -> Bool do
  groups == 8 && !compressed || groups < 8 && compressed
end

fn ipv6_boundary(source :: Input, at :: Int) -> Bool do
  let c = byte(source, at)
  !word(c) && c != 58 && !(c == 46 && alnum(byte(source, at + 1)))
end

fn ipv6_end(source :: Input, at :: Int, groups :: Int, compressed :: Bool) -> Int do
  if groups > 8 do
    return -1
  end
  let stop = h16_end(source, at, at + 5)
  if stop == at do
    if compressed && ipv6_size(groups, compressed) && ipv6_boundary(source, at) do
      at
    else
      -1
    end
  else if stop - at > 4 do
    -1
  else if byte(source, stop) == 46 && digit(byte(source, stop + 1)) do
    let v4 = ipv4_end(source, at, 1)
    if v4 > at && ipv6_size(groups + 2, compressed) && ipv6_boundary(source, v4) do
      v4
    else
      -1
    end
  else if byte(source, stop) == 58 do
    if byte(source, stop + 1) == 58 && !compressed do
      ipv6_end(source, stop + 2, groups + 1, true)
    else if hex(byte(source, stop + 1)) do
      ipv6_end(source, stop + 1, groups + 1, compressed)
    else
      -1
    end
  else if ipv6_size(groups + 1, compressed) && ipv6_boundary(source, stop) do
    stop
  else
    -1
  end
end

pub fn ip(source :: Input, at :: Int) -> Int do
  let previous = byte(source, at - 1)
  let before_previous = byte(source, at - 2)
  if word(previous) || (previous == 46 && alnum(before_previous)) do
    return at
  end
  let c = byte(source, at)
  let follows_hextet = previous == 58 && (hex(before_previous) || before_previous == 58)
  let v6 = if follows_hextet do
    -1
  else if c == 58 && byte(source, at + 1) == 58 do
    ipv6_end(source, at + 2, 0, true)
  else if hex(c) do
    ipv6_end(source, at, 0, false)
  else
    -1
  end
  if v6 > at do
    return v6
  end
  if digit(c) do
    let v4 = ipv4_end(source, at, 1)
    if v4 > at do
      return v4
    end
  end
  at
end
