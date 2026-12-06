from RecordJson import JsonValue
from Settings import quota_settings, new_error_template_settings, drift_settings, DriftLevel

test("quota defaults to 80 and 100 percent") do
  case quota_settings([]) do
    Ok(settings) -> assert_eq(settings.thresholds, [80, 100])
    Err(message) -> panic(message)
  end
end

test("quota retains explicit section 13 spend thresholds") do
  case quota_settings([("thresholds", JsonArray([JsonNumber("50"), JsonNumber("80"), JsonNumber("100")]))]) do
    Ok(settings) -> assert_eq(settings.thresholds, [50, 80, 100])
    Err(message) -> panic(message)
  end
end

test("quota accepts every whole percentage in a full bounded list") do
  let expected = for n in 1..101 do n end
  let values = List.map(expected, fn n -> JsonNumber("#{n}") end)
  case quota_settings([("thresholds", JsonArray(values))]) do
    Ok(settings) ->
      assert_eq(List.length(settings.thresholds), 100)
      assert_eq(settings.thresholds, expected)
    Err(message) -> panic(message)
  end
end

test("quota accepts a single configured threshold") do
  case quota_settings([("thresholds", JsonArray([JsonNumber("1")]))]) do
    Ok(settings) -> assert_eq(settings.thresholds, [1])
    Err(message) -> panic(message)
  end
end

test("new error template retains production and defaults min_count to five") do
  case new_error_template_settings([("env", JsonString("production"))]) do
    Ok(settings) ->
      assert_eq(settings.env, "production")
      assert_eq(settings.min_count, 5)
    Err(message) -> panic(message)
  end
end

test("new error template trims an environment and retains an explicit count") do
  case new_error_template_settings([("min_count", JsonNumber("12")), ("env", JsonString(" staging "))]) do
    Ok(settings) ->
      assert_eq(settings.env, "staging")
      assert_eq(settings.min_count, 12)
    Err(message) -> panic(message)
  end
end

test("new error template accepts the lower and upper configured count and bounded label") do
  let long_env = String.repeat("a", 256)
  case new_error_template_settings([("env", JsonString("production")), ("min_count", JsonNumber("1"))]) do
    Ok(settings) ->
      assert_eq(settings.env, "production")
      assert_eq(settings.min_count, 1)
    Err(message) -> panic(message)
  end
  case new_error_template_settings([("env", JsonString(long_env)), ("min_count", JsonNumber("1000000"))]) do
    Ok(settings) ->
      assert_eq(settings.env, long_env)
      assert_eq(settings.min_count, 1_000_000)
    Err(message) -> panic(message)
  end
end

test("drift info normalizes to Info") do
  case drift_settings([("level", JsonString("info"))]) do
    Ok(settings) ->
      case settings.level do
        DriftLevel.Info -> assert(true)
        _ -> panic("unexpected drift level")
      end
    Err(message) -> panic(message)
  end
end

test("drift warning normalizes to Warning") do
  case drift_settings([("level", JsonString("warning"))]) do
    Ok(settings) ->
      case settings.level do
        DriftLevel.Warning -> assert(true)
        _ -> panic("unexpected drift level")
      end
    Err(message) -> panic(message)
  end
end

test("drift breaking normalizes to Breaking") do
  case drift_settings([("level", JsonString("breaking"))]) do
    Ok(settings) ->
      case settings.level do
        DriftLevel.Breaking -> assert(true)
        _ -> panic("unexpected drift level")
      end
    Err(message) -> panic(message)
  end
end
