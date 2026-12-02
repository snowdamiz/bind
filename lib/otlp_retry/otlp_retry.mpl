pub fn should_retry(status :: Int, attempts_left :: Int) -> Bool do
  (status == 429 || status == 502 || status == 503 || status == 504) && attempts_left > 0
end
