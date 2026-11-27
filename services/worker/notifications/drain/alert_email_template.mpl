from EmailTemplate import EmailContent

fn field(context :: Json, key :: String) -> String!String do
  Json.as_string(Json.object_get(context, key)?)
end

fn display_name(name :: String, fallback :: String) -> String do
  if Regex.is_match(~r/\A[\p{L}\p{M}\p{N} _.,()!?&+'%\/\-]+\z/, name) do
    name
  else
    fallback
  end
end

fn summary_line(label :: String, value :: String) -> String do
  if value == "" do
    ""
  else
    "#{label}: #{value}\n"
  end
end

# Keep T8.7's plain-text subject, summary and links. The exact event projection
# contains no instance labels or historical peak samples to substitute.
pub fn render_alert_email(origin :: String, context :: Json) -> EmailContent!String do
  let kind = field(context, "kind")?
  let severity = field(context, "severity")?
  let rule_id = field(context, "rule_id")?
  let incident_id = field(context, "incident_id")?
  let org_slug = field(context, "org_slug")?
  let project_slug = field(context, "project_slug")?
  let slug = ~r/\A[a-z0-9]+(?:-[a-z0-9]+)*\z/
  if !Regex.is_match(slug, org_slug) || !Regex.is_match(slug, project_slug)
    || !Regex.is_match(~r/\Aalr_[A-Za-z0-9]{4,64}\z/, rule_id)
    || !Regex.is_match(~r/\A[0-9a-f]{8}(?:-[0-9a-f]{4}){3}-[0-9a-f]{12}\z/, incident_id)
    || (severity != "critical" && severity != "warning" && severity != "info") do
    return Err("invalid alert email context")
  end
  let project_name = display_name(field(context, "project_name")?, "Project")
  let rule_name = display_name(field(context, "rule_name")?, rule_id)
  let value = field(context, "value")?
  let threshold = field(context, "threshold")?
  let started = field(context, "started_at")?
  let occurred = field(context, "occurred_at")?
  let evaluation = summary_line("Evaluation window", field(context, "window")?)
  let (title, tag, summary) = case kind do
    "test" -> ("Alert firing", "test", "This is a test notification.\nStarted at: #{started}\n")
    "resolved" -> ("Alert resolved", "resolved", summary_line("Recovery value", value)
      <> summary_line("Recovery threshold", threshold) <> "Started at: #{started}\nResolved at: #{occurred}\n")
    "renotify" -> ("Alert still firing", severity, summary_line("Current value", value)
      <> summary_line("Threshold", threshold) <> evaluation <> "Started at: #{started}\nEvaluated at: #{occurred}\n")
    "firing" -> ("Alert firing", severity, summary_line("Current value", value)
      <> summary_line("Threshold", threshold) <> evaluation <> "Started at: #{started}\nEvaluated at: #{occurred}\n")
    _ -> return Err("unsupported alert email kind")
  end
  let alerts_url = "#{origin}/#{org_slug}/#{project_slug}/alerts"
  let subject = "[#{tag}] #{title}: #{rule_name} (#{project_name})"
  let body = "#{title} in #{project_name}.\n\nRule: #{rule_name}\nSeverity: #{severity}\n" <> summary
    <> "Incident ID: #{incident_id}\n\nView incident:\n#{alerts_url}/incidents/#{incident_id}\n"
    <> "\nView rule:\n#{alerts_url}/rules/#{rule_id}\n"
    <> "\nThis notification contains metric and scope summaries only. No log bodies or sample rows are included.\n"
  if Bytes.length(Bytes.from_utf8(subject)) > 250 || Bytes.length(Bytes.from_utf8(body)) > 4096 do
    return Err("alert email exceeds size limit")
  end
  Ok(EmailContent { subject: subject, body: body })
end
