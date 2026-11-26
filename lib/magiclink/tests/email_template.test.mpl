from EmailTemplate import render_template, email_content

fn fixture_slots(names :: List<String>,
  fixture :: Json,
  slots :: Map<String, String>) -> Result<Map<String, String>, String> do
  case names do
    [] -> Ok(slots)
    name :: rest ->
      let value = Json.as_string(Json.object_get(fixture, name)?)?
      fixture_slots(rest, fixture, Map.put(slots, name, value))
  end
end

fn verify_snapshot(name :: String, names :: List<String>) -> Result<Bool, String> do
  let template = File.read("../../templates/email/#{name}.txt")?
  let fixture = Json.parse(File.read("../../templates/fixtures/email/#{name}.json")?)?
  let expected = File.read("../../templates/snapshots/email/#{name}.txt")?
  let actual = render_template(template, fixture_slots(names, fixture, Map.new())?)?
  let email = email_content(actual)?
  Ok(actual == expected && "Subject: #{email.subject}\n\n#{email.body}" == expected)
end

test("Mesh renders the magic-link fixture to the repository snapshot") do
  case verify_snapshot("magic_link",
    ["recipient_email", "magic_link_url", "expires_in_minutes", "support_email"]) do
    Ok(matches) -> assert(matches)
    Err(error) ->
      println(error)
      assert(false)
  end
end

test("Mesh renders the member-invitation fixture to the repository snapshot") do
  let slots = [
    "organization_name",
    "inviter_name",
    "role",
    "invite_url",
    "recipient_email",
    "expires_in_days",
    "support_email"
  ]
  case verify_snapshot("member_invitation", slots) do
    Ok(matches) -> assert(matches)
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
    "{{}}"
  ] do
    case render_template(template, slots) do
      Ok(_) -> assert(false)
      Err(_) -> ()
    end
  end
  for value in ["", "header\r", "line\n", "zero\0"] do
    case render_template("{{name}}", %{"name" => value}) do
      Ok(_) -> assert(false)
      Err(_) -> ()
    end
  end
end
