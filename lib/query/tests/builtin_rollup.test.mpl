from BuiltinRollup import BuiltinRollupQuery, BuiltinRollupName, BuiltinGroupDimension, decode_builtin_rollup_query, builtin_rollup_measure_name
from RecordJson import parse_json_value

fn decoded(document :: String) -> BuiltinRollupQuery do
  case parse_json_value(document) do
    Ok(value) ->
      case decode_builtin_rollup_query(value) do
        Ok(query) -> query
        Err(reason) -> panic(reason)
      end
    Err(reason) -> panic(reason)
  end
end

fn expect_omitted_scope(query :: BuiltinRollupQuery) do
  assert_eq(Option.is_none(query.scope.env), true)
  assert_eq(Option.is_none(query.scope.service_scope), true)
  assert_eq(Option.is_none(query.scope.release), true)
end

test("log_count decodes to typed name and measure with omitted defaults") do
  let query = decoded("""{"builtin":"log_count"}""")
  case query.name do
    BuiltinRollupName.LogCount -> ()
    _ -> panic("expected LogCount")
  end
  assert_eq(builtin_rollup_measure_name(query.name), "log_count")
  expect_omitted_scope(query)
  assert_eq(List.length(query.group_by), 0)
end

test("error_count decodes to typed name and measure with omitted defaults") do
  let query = decoded("""{"builtin":"error_count"}""")
  case query.name do
    BuiltinRollupName.ErrorCount -> ()
    _ -> panic("expected ErrorCount")
  end
  assert_eq(builtin_rollup_measure_name(query.name), "error_count")
  expect_omitted_scope(query)
  assert_eq(List.length(query.group_by), 0)
end

test("error_rate decodes to typed name and measure with omitted defaults") do
  let query = decoded("""{"builtin":"error_rate"}""")
  case query.name do
    BuiltinRollupName.ErrorRate -> ()
    _ -> panic("expected ErrorRate")
  end
  assert_eq(builtin_rollup_measure_name(query.name), "error_rate")
  expect_omitted_scope(query)
  assert_eq(List.length(query.group_by), 0)
end

test("event_count decodes to typed name and measure with omitted defaults") do
  let query = decoded("""{"builtin":"event_count"}""")
  case query.name do
    BuiltinRollupName.EventCount -> ()
    _ -> panic("expected EventCount")
  end
  assert_eq(builtin_rollup_measure_name(query.name), "event_count")
  expect_omitted_scope(query)
  assert_eq(List.length(query.group_by), 0)
end

test("active_actors decodes to typed name and measure with omitted defaults") do
  let query = decoded("""{"builtin":"active_actors"}""")
  case query.name do
    BuiltinRollupName.ActiveActors -> ()
    _ -> panic("expected ActiveActors")
  end
  assert_eq(builtin_rollup_measure_name(query.name), "active_actors")
  expect_omitted_scope(query)
  assert_eq(List.length(query.group_by), 0)
end

test("canonical section 12 error rate retains production environment and service group") do
  let query = decoded("""
{
  "builtin": "error_rate",
  "scope": {
    "env": "production"
  },
  "group_by": [
    "service"
  ]
}
""")
  case query.name do
    BuiltinRollupName.ErrorRate -> ()
    _ -> panic("expected ErrorRate")
  end
  assert_eq(builtin_rollup_measure_name(query.name), "error_rate")
  case query.scope.env do
    Some(env) -> assert_eq(env, "production")
    None -> panic("expected production environment")
  end
  assert_eq(Option.is_none(query.scope.service_scope), true)
  assert_eq(Option.is_none(query.scope.release), true)
  case query.group_by do
    [BuiltinGroupDimension.Service] -> ()
    _ -> panic("expected ordered Service grouping")
  end
end

test("event grouping decodes to its exact typed dimension") do
  let query = decoded("""{"builtin":"log_count","group_by":["event"]}""")
  case query.name do
    BuiltinRollupName.LogCount -> ()
    _ -> panic("expected LogCount")
  end
  assert_eq(builtin_rollup_measure_name(query.name), "log_count")
  expect_omitted_scope(query)
  case query.group_by do
    [BuiltinGroupDimension.Event] -> ()
    _ -> panic("expected ordered Event grouping")
  end
end

test("template grouping decodes to its exact typed dimension") do
  let query = decoded("""{"builtin":"log_count","group_by":["template"]}""")
  case query.name do
    BuiltinRollupName.LogCount -> ()
    _ -> panic("expected LogCount")
  end
  assert_eq(builtin_rollup_measure_name(query.name), "log_count")
  expect_omitted_scope(query)
  case query.group_by do
    [BuiltinGroupDimension.Template] -> ()
    _ -> panic("expected ordered Template grouping")
  end
end

test("env grouping decodes to its exact typed dimension") do
  let query = decoded("""{"builtin":"log_count","group_by":["env"]}""")
  case query.name do
    BuiltinRollupName.LogCount -> ()
    _ -> panic("expected LogCount")
  end
  assert_eq(builtin_rollup_measure_name(query.name), "log_count")
  expect_omitted_scope(query)
  case query.group_by do
    [BuiltinGroupDimension.Env] -> ()
    _ -> panic("expected ordered Env grouping")
  end
end

test("release grouping decodes to its exact typed dimension") do
  let query = decoded("""{"builtin":"log_count","group_by":["release"]}""")
  case query.name do
    BuiltinRollupName.LogCount -> ()
    _ -> panic("expected LogCount")
  end
  assert_eq(builtin_rollup_measure_name(query.name), "log_count")
  expect_omitted_scope(query)
  case query.group_by do
    [BuiltinGroupDimension.Release] -> ()
    _ -> panic("expected ordered Release grouping")
  end
end

test("severity grouping decodes to its exact typed dimension") do
  let query = decoded("""{"builtin":"log_count","group_by":["severity"]}""")
  case query.name do
    BuiltinRollupName.LogCount -> ()
    _ -> panic("expected LogCount")
  end
  assert_eq(builtin_rollup_measure_name(query.name), "log_count")
  expect_omitted_scope(query)
  case query.group_by do
    [BuiltinGroupDimension.Severity] -> ()
    _ -> panic("expected ordered Severity grouping")
  end
end

test("all explicit scope labels and two groups retain their authored order") do
  let query = decoded("""{"builtin":"active_actors","scope":{"env":"staging","service":"checkout","release":"2026.12"},"group_by":["severity","event"]}""")
  case query.name do
    BuiltinRollupName.ActiveActors -> ()
    _ -> panic("expected ActiveActors")
  end
  assert_eq(builtin_rollup_measure_name(query.name), "active_actors")
  case query.scope.env do
    Some(env) -> assert_eq(env, "staging")
    None -> panic("expected staging environment")
  end
  case query.scope.service_scope do
    Some(service_label) -> assert_eq(service_label, "checkout")
    None -> panic("expected checkout service")
  end
  case query.scope.release do
    Some(release) -> assert_eq(release, "2026.12")
    None -> panic("expected release label")
  end
  case query.group_by do
    [BuiltinGroupDimension.Severity, BuiltinGroupDimension.Event] -> ()
    _ -> panic("expected ordered Severity, Event grouping")
  end
end

test("two common dimensions also retain the reverse authored order") do
  let query = decoded("""{"builtin":"event_count","group_by":["event","severity"]}""")
  case query.name do
    BuiltinRollupName.EventCount -> ()
    _ -> panic("expected EventCount")
  end
  assert_eq(builtin_rollup_measure_name(query.name), "event_count")
  expect_omitted_scope(query)
  case query.group_by do
    [BuiltinGroupDimension.Event, BuiltinGroupDimension.Severity] -> ()
    _ -> panic("expected ordered Event, Severity grouping")
  end
end

test("explicit empty scope and grouping preserve absence and empty defaults") do
  let query = decoded("""{"builtin":"error_count","scope":{},"group_by":[]}""")
  case query.name do
    BuiltinRollupName.ErrorCount -> ()
    _ -> panic("expected ErrorCount")
  end
  assert_eq(builtin_rollup_measure_name(query.name), "error_count")
  expect_omitted_scope(query)
  assert_eq(List.length(query.group_by), 0)
end
