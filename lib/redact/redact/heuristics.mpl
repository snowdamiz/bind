from Redact.Lexer import (
  Input,
  byte,
  alnum,
  digit,
  run
)

fn base64(c :: Int) -> Bool do
  alnum(c) || c == 43 || c == 47 || c == 45 || c == 95
end

fn histogram(source :: Input, at :: Int, stop :: Int, counts :: Map<Int, Int>) -> Map<Int, Int> do
  if at == stop do
    return counts
  end
  let c = byte(source, at)
  let previous = if Map.has_key(counts, c) do
    Map.get(counts, c)
  else
    0
  end
  histogram(source, at + 1, stop, Map.put(counts, c, previous + 1))
end

# With x in [1, 2), t is at most 1/3. Twelve terms make the error < 1e-12.
fn log_series(t_squared :: Float,
  power :: Float,
  divisor :: Float,
  remaining :: Int,
  sum :: Float) -> Float do
  if remaining == 0 do
    sum
  else
    log_series(t_squared, power * t_squared, divisor + 2.0, remaining - 1, sum + power / divisor)
  end
end

fn log2(value :: Float, exponent :: Float) -> Float do
  if value >= 2.0 do
    return log2(value / 2.0, exponent + 1.0)
  end
  let t = (value - 1.0) / (value + 1.0)
  exponent + 2.8853900817779268 * log_series(t * t, t, 1.0, 12, 0.0)
end

fn entropy(counts :: List<Int>, at :: Int, total :: Float, sum :: Float) -> Float do
  if at == List.length(counts) do
    return sum
  end
  let count = Float.from(List.get(counts, at))
  let probability = count / total
  entropy(counts, at + 1, total, sum + probability * log2(total / count, 0.0))
end

pub fn high_entropy(source :: Input, at :: Int) -> Int do
  if !base64(byte(source, at)) || base64(byte(source, at - 1)) do
    return at
  end
  let stop = run(source, at + 1, base64)
  let length = stop - at
  if length < 24 do
    return at
  end
  let counts = Map.values(histogram(source, at, stop, Map.new()))
  let total = Float.from(length)
  let bits = entropy(counts, 0, total, 0.0)
  if bits > 3.5 do
    if byte(source, stop) == 61 && byte(source, stop + 1) == 61 do
      stop + 2
    else if byte(source, stop) == 61 && !base64(byte(source, stop + 1)) do
      stop + 1
    else
      stop
    end
  else
    at
  end
end

pub fn long_digits(source :: Input, at :: Int) -> Int do
  if !digit(byte(source, at)) || digit(byte(source, at - 1)) do
    return at
  end
  let stop = run(source, at + 1, digit)
  if stop - at >= 9 do
    stop
  else
    at
  end
end
