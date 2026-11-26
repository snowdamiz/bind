from Logs import LogsQuery

pub fn live_bounds(query :: LogsQuery, now_ns :: Int) -> LogsQuery!String do
  let day = 86_400_000_000_000
  let open_end = 9_223_372_036_854_775_807
  if query.page_after != None do
    return Err("A live subscription cannot use a history cursor.")
  end
  if query.from_ns < now_ns - day || query.from_ns >= query.until_ns
    || query.from_ns >= now_ns + day
    || (query.until_ns != open_end && query.until_ns > now_ns + day) do
    return Err("Use a live range within one day of the server clock.")
  end
  let until = if query.until_ns == open_end do now_ns + day else query.until_ns end
  Ok(%{query | until_ns: until})
end
