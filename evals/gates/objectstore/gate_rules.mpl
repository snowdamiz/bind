# The gate accepts ordinals 1..1000. Zero is only the first start-after anchor.
pub fn valid_gate_ordinal(index :: Int) -> Bool do
  index >= 1 && index <= 1000
end

pub fn ordinal(index :: Int) -> String do
  let padded = "000000#{index}"
  let length = String.length(padded)
  String.slice(padded, length - 6, length)
end

pub fn object_key(prefix :: String, index :: Int) -> String do
  "#{prefix}#{ordinal(index)}.bin"
end
