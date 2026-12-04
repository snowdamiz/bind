from EmailTemplate import render_template, email_content

# Decode the entire object, not a projection of the expected names. An
# unexpected fixture key must reach the renderer and cause rejection.
struct FixtureSlots do
  slots :: Map<String, String>
end deriving(Json)

fn fixture_slots(text :: String) -> Result<Map<String, String>, String> do
  let fixture = Json.parse(text)?
  let wrapped = FixtureSlots.from_json(Json.encode(json { slots: fixture }))?
  Ok(wrapped.slots)
end

# The repo's test runner starts in the repository root; a developer can
# also invoke meshc test from the templates package directory.
fn read_fixture(path :: String) -> Result<String, String> do
  case File.read("templates/" <> path) do
    Ok(text)
    Err(_) -> File.read(path)
  end
end

fn verify_snapshot(channel :: String, name :: String, count :: Int) -> Result<Bool, String> do
  let template = read_fixture("#{channel}/#{name}.txt")?
  let slots = fixture_slots(read_fixture("fixtures/#{channel}/#{name}.json")?)?
  let expected = read_fixture("snapshots/#{channel}/#{name}.txt")?
  let actual = render_template(template, slots)?
  let extra = render_template(template, Map.put(slots, "unused_slot", "synthetic"))
  let missing = List.all(Map.keys(slots),
    fn key -> Result.is_err(render_template(template, Map.delete(slots, key))) end)
  let format_matches = if channel == "email" do
    let email = email_content(actual)?
    "Subject: #{email.subject}\n\n#{email.body}" == expected
  else
    true
  end
  Ok(Map.size(slots) == count
    && actual == expected
    && format_matches
    && Result.is_err(extra)
    && missing)
end

test("Mesh renders the magic-link fixture to the repository snapshot") do
  case verify_snapshot("email", "magic_link", 4) do
    Ok(matches) -> assert(matches)
    Err(error) ->
      println(error)
      assert(false)
  end
end

test("Mesh renders the member-invitation fixture to the repository snapshot") do
  case verify_snapshot("email", "member_invitation", 7) do
    Ok(matches) -> assert(matches)
    Err(error) ->
      println(error)
      assert(false)
  end
end

test("Mesh renders email/alert_firing fixture to the repository snapshot") do
  case verify_snapshot("email", "alert_firing", 12) do
    Ok(matches) -> assert(matches)
    Err(error) ->
      println(error)
      assert(false)
  end
end

test("Mesh renders email/alert_resolved fixture to the repository snapshot") do
  case verify_snapshot("email", "alert_resolved", 13) do
    Ok(matches) -> assert(matches)
    Err(error) ->
      println(error)
      assert(false)
  end
end

test("Mesh renders email/drift_finding fixture to the repository snapshot") do
  case verify_snapshot("email", "drift_finding", 14) do
    Ok(matches) -> assert(matches)
    Err(error) ->
      println(error)
      assert(false)
  end
end

test("Mesh renders email/quota_threshold fixture to the repository snapshot") do
  case verify_snapshot("email", "quota_threshold", 15) do
    Ok(matches) -> assert(matches)
    Err(error) ->
      println(error)
      assert(false)
  end
end

test("Mesh renders email/ingestion_stopped fixture to the repository snapshot") do
  case verify_snapshot("email", "ingestion_stopped", 12) do
    Ok(matches) -> assert(matches)
    Err(error) ->
      println(error)
      assert(false)
  end
end

test("Mesh renders slack/alert_firing fixture to the repository snapshot") do
  case verify_snapshot("slack", "alert_firing", 12) do
    Ok(matches) -> assert(matches)
    Err(error) ->
      println(error)
      assert(false)
  end
end

test("Mesh renders slack/alert_resolved fixture to the repository snapshot") do
  case verify_snapshot("slack", "alert_resolved", 13) do
    Ok(matches) -> assert(matches)
    Err(error) ->
      println(error)
      assert(false)
  end
end

test("Mesh renders slack/drift_finding fixture to the repository snapshot") do
  case verify_snapshot("slack", "drift_finding", 14) do
    Ok(matches) -> assert(matches)
    Err(error) ->
      println(error)
      assert(false)
  end
end

test("Mesh renders slack/quota_threshold fixture to the repository snapshot") do
  case verify_snapshot("slack", "quota_threshold", 15) do
    Ok(matches) -> assert(matches)
    Err(error) ->
      println(error)
      assert(false)
  end
end

test("Mesh renders slack/ingestion_stopped fixture to the repository snapshot") do
  case verify_snapshot("slack", "ingestion_stopped", 12) do
    Ok(matches) -> assert(matches)
    Err(error) ->
      println(error)
      assert(false)
  end
end

test("Mesh fixture decoder retains unknown keys for exact slot validation") do
  case fixture_slots("{\"name\":\"example\",\"unused_slot\":\"extra\"}") do
    Ok(slots) ->
      assert_eq(Map.size(slots), 2)
      assert_eq(Map.get(slots, "unused_slot"), "extra")
      assert(Result.is_err(render_template("{{name}}", slots)))
    Err(error) ->
      println(error)
      assert(false)
  end
end

test("Mesh preserves literal slot syntax in values and rejects invalid substitutions") do
  let slots = %{"name" => "{{literal}}"}
  case render_template("Hello {{name}} and {{name}}.", slots) do
    Ok(output) -> assert_eq(output, "Hello {{literal}} and {{literal}}.")
    Err(_) -> assert(false)
  end
  for template in [
    "no slots",
    "{{missing}}",
    "{{name",
    "{{name}}}}",
    "}}{{name}}",
    "{{ name}}",
    "{{na{{me}}",
    "{{name}} trailing {{",
    "{{name}} stray }}",
    "{{}}"
  ] do
    case render_template(template, slots) do
      Ok(_) -> assert(false)
      Err(_) -> ()
    end
  end
  for value in ["", "header\r", "line\n", "zero\0", "a\r\nb"] do
    case render_template("{{name}}", %{"name" => value}) do
      Ok(_) -> assert(false)
      Err(_) -> ()
    end
  end
end

test("Mesh renders adjacent repeated and terminal slots without rescanning UTF-8 values") do
  let slots = %{"a" => "é🙂{{b}}", "b" => "東京}}"}
  assert_eq(render_template("始{{a}}{{b}}{{a}}", slots), Ok("始é🙂{{b}}東京}}é🙂{{b}}"))
  assert_eq(render_template("{{a}}", %{"a" => "é🙂"}), Ok("é🙂"))
  assert_eq(render_template("{{a}}}", %{"a" => "value"}), Ok("value}"))
  assert_eq(render_template("literal { and }", Map.new()), Ok("literal { and }"))
  assert_eq(render_template("", Map.new()), Ok(""))
  assert_eq(render_template("{{a}}", %{"a" => " "}), Ok(" "))
  assert(Result.is_err(render_template("{{a}}", Map.new())))
  assert(Result.is_err(render_template("{{a}}{{a}}", slots)))
  assert(Result.is_err(render_template("literal", slots)))
  assert(Result.is_err(render_template("{{a}}{{c}}", slots)))
end

test("Mesh slot character predicates accept exactly ASCII lowercase head and ASCII alphanumeric underscore tail") do
  for name in ["a", "z", "aa", "az", "a0", "a9", "a_", "z_09"] do
    assert_eq(render_template("{{" <> name <> "}}", Map.put(Map.new(), name, "ok")), Ok("ok"))
  end
  for name in [
    "",
    "`",
    "{",
    "A",
    "Z",
    "0",
    "9",
    "_",
    "é",
    "aA",
    "a/",
    "a:",
    "a^",
    "a`",
    "a{",
    "aé",
    "a ",
    "a\t",
    "a\r",
    "a\n",
    "a\0"
  ] do
    assert(Result.is_err(render_template("{{" <> name <> "}}", Map.put(Map.new(), name, "bad"))))
  end
end

test("Mesh email parser rejects missing or trim-empty subject and body and invalid headers") do
  # The non-ASCII blank cases use U+00A0 and U+3000.
  for text in [
    "",
    "Subject: ",
    "No subject\n\nBody\n",
    "Subject: One\nBody\n",
    "Subject: One\nnot blank\n\nBody\n",
    "Subject: \n\nBody\n",
    "Subject:  \t \n\nBody\n",
    "Subject:  　\n\nBody\n",
    "Subject: café\r\n\nBody\n",
    "Subject: café\0\n\nBody\n",
    "Subject: One\n\n",
    "Subject: One\n\n \t\n\n",
    "Subject: One\n\n 　\n"
  ] do
    assert(Result.is_err(email_content(text)))
  end
  case render_template("Subject: {{name}}\n\nBody\n", %{"name" => " \t "}) do
    Ok(text) -> assert(Result.is_err(email_content(text)))
    Err(_) -> assert(false)
  end
  case render_template("Subject: One\n\n{{name}}\n", %{"name" => " \t "}) do
    Ok(text) -> assert(Result.is_err(email_content(text)))
    Err(_) -> assert(false)
  end
end

test("Mesh email parser preserves nonblank subject and plain-text body verbatim") do
  let text = "Subject:   café 東京 🙂  \n\nFirst line\n\nSecond {{literal}}\n"
  case email_content(text) do
    Ok(email) ->
      assert_eq(email.subject, "  café 東京 🙂  ")
      assert_eq(email.body, "First line\n\nSecond {{literal}}\n")
      assert_eq("Subject: #{email.subject}\n\n#{email.body}", text)
    Err(_) -> assert(false)
  end
end
