from Guard import (
  GuardedInput,
  GuardValue,
  GuardPolicy,
  PiiClass,
  ContextLimit,
  GuardBlock,
  guard_request,
  request_body,
  model_host
)
from RecordJson import JsonValue, parse_json_value

fn from_json(value :: JsonValue) -> GuardValue!String do
  case value do
    JsonString(text) -> Ok(TextValue(text))
    JsonArray(items) ->
      let values = for item in items do
        from_json(item)?
      end
      Ok(ArrayValue(values))
    _ -> Err("fixture expects decoded strings")
  end
end

fn sample() -> GuardValue do
  ObjectValue([
    ("id", Classified(PseudonymousId, TextValue("fixture-user-id"))),
    ("email", Classified(Email, TextValue("fixture-email-value"))),
    ("recipient_phone", Classified(Phone, TextValue("fixture-phone-value"))),
    ("remote_ip", Classified(Ip, TextValue("fixture-ip-value"))),
    ("name", Classified(Name, TextValue("Fixture Name"))),
    ("home", Classified(Address, TextValue("Fixture Street"))),
    ("credential", Classified(SecretField, IntValue(624037))),
    ("note", Classified(FreeText, ArrayValue([TextValue("fixture customer note")]))),
    ("duration_ns", Classified(NoPii, IntValue(123456789))),
    ("rate", Classified(NoPii, FloatValue(72.5))),
    ("count_text", TextValue("123456789")),
    ("password", ObjectValue([("label", TextValue("fixture compound secret"))]))
  ])
end

fn body(mode :: String, corpus :: GuardValue, bytes :: Int) -> GuardValue do
  let only = if mode == "empty_allowlist" do
    []
  else
    [TextValue("fixture/US")]
  end
  let values = case mode do
    "chat" -> [
      ("model", TextValue("fixture/model")),
      ("messages",
        ArrayValue([
          ObjectValue([
            ("role", TextValue("user")),
            ("content",
              JsonText(ObjectValue([
                ("name", Classified(Name, TextValue("Fixture Name"))),
                ("duration_ns", IntValue(123456789)),
                ("snippet", CodeSnippet("src/chat.ts", "logger.info('fixture@example.test')"))
              ])))
          ])
        ]))
    ]
    "seeded" -> [
      ("samples", corpus),
      ("classified", sample()),
      ("question", TextValue("Who is fixture+chat@example.test?")),
      ("summary", TextValue("src=192.0.2.17")),
      ("snippet", CodeSnippet("src/app.ts", "const db = \"https://fixture:demo@example.test/x\"")),
      ("escaped_snippet", CodeSnippet("src/app.ts", "const x = \"\\u0067hp_SYNTHETIC_ESCAPED\"")),
      ("escaped_swift", CodeSnippet("Sources/App.swift", "let x = \"\\u{67}hp_SYNTHETIC_SWIFT\"")),
      ("clean_snippet", CodeSnippet("src/clean.ts", "console.log(\"line\\nend\")")),
      ("tagged",
        TextValue("<email:0123456789abcdef> <phone:~"
          <> String.repeat("0123456789abcdef", 4)
          <> ">"))
    ]
    "denied_path" -> [("snippet", CodeSnippet("src/.ENV.local", "synthetic denied path contents"))]
    "denied_directory" -> [
      ("snippet", CodeSnippet("src/Secrets/fixture.ts", "synthetic denied path contents"))
    ]
    "denied_key" -> [("snippet", CodeSnippet("src/Foo.KEY", "synthetic denied path contents"))]
    "denied_pem" -> [("snippet", CodeSnippet("src/Foo.pem", "synthetic denied path contents"))]
    "denied_tfvars" -> [
      ("snippet", CodeSnippet("src/Foo.tfvars.json", "synthetic denied path contents"))
    ]
    "residual" -> [("samples", TextValue("Authorization: \"fixture residual\""))]
    "scan_error" -> [("samples", TextValue("fixture detector error"))]
    "scan_panic" -> [("samples", TextValue("fixture detector panic"))]
    "unsafe_key" -> [("fixture+key@example.test", TextValue("synthetic value"))]
    "duplicate_provider" -> [("provider", ObjectValue([("only", ArrayValue([]))]))]
    _ -> [("samples", TextValue(String.repeat("界", bytes / 3) <> String.repeat(" ", bytes % 3)))]
  end
  ObjectValue([("provider", ObjectValue([("only", ArrayValue(only))]))] ++ values)
end

fn policy(mode :: String, previous :: Int) -> GuardPolicy do
  GuardPolicy {
    model_processing: mode != "opt_out",
    target_host: if mode == "wrong_host" do
      "us.openrouter.ai.fixture.test"
    else
      model_host()
    end,
    context: if previous < 0 do
      Enrich
    else
      Investigate(previous)
    end,
    time_budget_ms: if mode == "timeout" do
      0
    else if mode == "expires" do
      1
    else
      5000
    end,
    extra_vendor_prefixes: if mode == "detector_error" do
      ["invalid prefix"]
    else
      ["fixture-provider-"]
    end
  }
end

fn observe(port :: String, input :: GuardedInput) -> Unit!String do
  let response = Http.build(:post, "http://127.0.0.1:#{port}/v1/chat/completions")
    |> Http.timeout(2000)
    |> Http.max_redirects(0)
    |> Http.header("Content-Type", "application/json")
    |> Http.body(request_body(input))
    |> Http.send()?
  if response.status != 200 do
    return Err("loopback observer rejected the request")
  end
  Ok(())
end

fn run(args :: List<String>) -> String!String do
  let mode = List.get(args, 1)
  let port = List.get(args, 2)
  let file = List.get(args, 3)
  let corpus = from_json(parse_json_value(File.read(file)?)?)?
  let bytes = Option.ok_or(String.to_int(List.get(args, 4)), "invalid fixture size")?
  let previous = Option.ok_or(String.to_int(List.get(args, 5)), "invalid fixture token count")?
  case guard_request(policy(mode, previous), body(mode, corpus, bytes)) do
    Ok(input) ->
      observe(port, input)?
      Ok("sent")
    Err(reason) ->
      case reason do
        ProjectOptedOut -> Ok("opt out")
        InvalidTarget -> Ok("invalid target")
        InvalidEndpointList -> Ok("invalid endpoints")
        ContextExceeded -> Ok("context exceeded")
        GuardTimedOut -> Ok("timed out")
        DetectorFailed -> Ok("detector failed")
        DeniedSourcePath -> Ok("denied path")
        InvalidRequest -> Ok("invalid request")
        ResidualSecret(detector) -> Ok("residual " <> detector)
      end
  end
end

fn main() do
  case run(Env.args()) do
    Ok(status) -> println(status)
    Err(error) -> panic(error)
  end
end
