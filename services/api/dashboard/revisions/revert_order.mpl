pub fn positions(ids :: List<String>) -> Map<String, Int> do
  Map.from_list(for (index, id) in List.enumerate(ids) do (id, index) end)
end

fn precedes(order :: Map<String, Int>, left :: String, right :: String) -> Bool do
  Map.get(order, left) < Map.get(order, right)
end

fn check_order(path :: String, earlier :: Map<String, Int>, applied :: List<String>,
  live :: Map<String, Int>) -> Unit!String do
  for (index, left) in List.enumerate(applied) do
    for offset in (index + 1)..List.length(applied) do
      let right = List.get(applied, offset)
      let shared = Map.has_key(earlier, left) && Map.has_key(earlier, right)
      let present = Map.has_key(live, left) && Map.has_key(live, right)
      let reordered = shared && precedes(earlier, right, left)
      if (reordered && !present) || (present && (reordered || !shared) && !precedes(live, left, right)) do
        return Err("dashboard_revert_conflict #{path} (order)")
      end
    end
  end
  Ok(())
end

fn merge_order(path :: String, earlier :: Map<String, Int>, applied :: Map<String, Int>,
  survivors :: List<String>) -> List<String>!String do
  # Preserve each pair's live order unless that pair was reordered by the target.
  let indexed = List.enumerate(survivors)
  let ranked = for (index, right) in indexed do
    let contributions = for (offset, left) in indexed do
      let was_present = Map.has_key(earlier, left) && Map.has_key(earlier, right)
        && Map.has_key(applied, left) && Map.has_key(applied, right)
      let flipped = was_present && precedes(earlier, left, right) != precedes(applied, left, right)
      if (flipped && precedes(earlier, left, right)) || (!flipped && offset < index) do
        1
      else
        0
      end
    end
    let rank = List.reduce(contributions, 0, fn count, value -> count + value end)
    let placement = (rank, right)
    placement
  end
  let sorted = List.sort(ranked, fn a, b -> Tuple.first(a) - Tuple.first(b) end)
  # A consistent order has exactly one member at each rank.
  for (index, pair) in List.enumerate(sorted) do
    if Tuple.first(pair) != index do
      return Err("dashboard_revert_conflict #{path} (order)")
    end
  end
  Ok(List.map(sorted, fn pair -> Tuple.second(pair) end))
end

fn restore_order(earlier :: List<String>, applied :: Map<String, Int>,
  survivors :: List<String>) -> List<String> do
  let kept = Set.from_list(survivors)
  # Restored IDs go after their nearest surviving predecessor, or at the start.
  let (_, restored) = List.reduce(earlier, ("", Map.new()), fn state, id do
    let (anchor, groups) = state
    if Set.contains(kept, id) do
      return (id, groups)
    end
    if Map.has_key(applied, id) do
      return state
    end
    let group = if Map.has_key(groups, anchor) do Map.get(groups, anchor) else [] end
    let updated = (anchor, Map.put(groups, anchor, [id] ++ group))
    updated
  end)
  let ordered = for id in [""] ++ survivors do
    let group = if Map.has_key(restored, id) do List.reverse(Map.get(restored, id)) else [] end
    if id == "" do group else [id] ++ group end
  end
  List.flatten(ordered)
end

pub fn inverse_order(path :: String, earlier :: List<String>, applied :: List<String>,
  live :: List<String>) -> List<String>!String do
  if earlier == applied do
    return Ok(live)
  end
  if applied == live do
    return Ok(earlier)
  end
  let earlier_positions = positions(earlier)
  let applied_positions = positions(applied)
  let live_positions = positions(live)
  let shared_earlier = List.filter(earlier, fn id -> Map.has_key(applied_positions, id) end)
  let shared_applied = List.filter(applied, fn id -> Map.has_key(earlier_positions, id) end)
  let reordered = shared_earlier != shared_applied
  let applied_still_live = List.filter(applied, fn id -> Map.has_key(live_positions, id) end)
  let live_in_applied = List.filter(live, fn id -> Map.has_key(applied_positions, id) end)
  if applied_still_live != live_in_applied || (reordered && List.length(applied_still_live) != List.length(applied)) do
    check_order(path, earlier_positions, applied, live_positions)?
  end
  let survivors = List.filter(live, fn id ->
    !Map.has_key(applied_positions, id) || Map.has_key(earlier_positions, id)
  end)
  let ordered = if reordered do
    merge_order(path, earlier_positions, applied_positions, survivors)?
  else
    survivors
  end
  Ok(restore_order(earlier, applied_positions, ordered))
end
