from WrapperDiscovery import seal_wrappers, sink_snapshot

test("construct view") do
  case seal_wrappers("probe", [], [], []) do
    Ok(view) -> assert_eq(List.length(sink_snapshot(view)), 0)
    Err(message) -> panic(message)
  end
end
