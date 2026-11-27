from ArchetypeInput import (
  ActorActivity, ActorHistory, ArchetypeInput, AuthorizedEvent, AuthorizedField,
  EntityLink, FieldKind, FieldSemantic, FieldStats, ReleaseVolume
)

fn field(id :: String, name :: String, semantic :: FieldSemantic, kind :: FieldKind) -> AuthorizedField do
  AuthorizedField { id: "fld_" <> id, name: name, semantic: semantic, kind: kind, unit: None,
    grouping_allowed: true, stats_7d: None }
end

fn stats(missing :: Option<Float>, cardinality :: Option<Int>, samples :: Option<Int>) -> Option<FieldStats> do
  Some(FieldStats { null_rate: missing, distinct_values: cardinality, non_null_values: samples })
end

fn event(id :: String, name :: String) -> AuthorizedEvent do
  AuthorizedEvent { id: "evt_" <> id, name: name, severity: Some(16), fields: [],
    actor_link: None, account_link: None, events_7d: None, actor_activity: None }
end

fn actor_event(id :: String, name :: String, reached :: Int, first :: Int,
  median :: Option<Int>) -> AuthorizedEvent do
  let base = event(id, name)
  %{base | actor_link: Some(EntityLink { entity_id: "ent_User", field_id: "fld_Actor" <> id, present_rows_7d: Some(50) }),
    events_7d: Some(100), actor_activity: Some(ActorActivity {
      reached_actors: reached, first_actors: first, median_seconds_from_first: median
    })}
end

fn rename_event(event :: AuthorizedEvent) -> AuthorizedEvent do
  let fields = List.map(List.reverse(event.fields), fn field -> %{field | name: "Renamed " <> field.name} end)
  %{event | name: "Renamed " <> event.name, fields: fields}
end

fn history(days :: Int, actors :: Int) -> Option<ActorHistory> do
  Some(ActorHistory { days: days, distinct_actors: actors })
end

pub fn scenario(name :: String) -> ArchetypeInput!String do
  let money = field("Amount", "amount", FieldSemantic.Money, FieldKind.Decimal)
  let money = %{money | unit: Some("EUR"), stats_7d: stats(Some(0.099), None, None)}
  let plan = field("Plan", "plan", FieldSemantic.Other, FieldKind.Text)
  let plan = %{plan | stats_7d: stats(None, Some(20), None)}
  let duration = field("Latency", "duration", FieldSemantic.Duration, FieldKind.Integer)
  let duration = %{duration | unit: Some("ms"), stats_7d: stats(None, None, Some(1000))}
  let route = field("Route", "path", FieldSemantic.UrlPath, FieldKind.Text)
  let route = %{route | stats_7d: stats(None, Some(200), None)}
  let feature = field("Flag", "completed", FieldSemantic.Flag, FieldKind.Boolean)
  let status = field("Status", "status", FieldSemantic.HttpStatus, FieldKind.Integer)
  let error_type = field("Error", "exception", FieldSemantic.ErrorType, FieldKind.Text)
  let error_message = field("Message", "message", FieldSemantic.ErrorMessage, FieldKind.Text)
  let count = field("Count", "attempts", FieldSemantic.Count, FieldKind.Integer)
  let bytes = field("BodySize", "transferred bytes", FieldSemantic.Bytes, FieldKind.Integer)
  let ratio = field("Ratio", "hit ratio", FieldSemantic.Ratio, FieldKind.Decimal)
  let country = field("Country", "country", FieldSemantic.GeoCountry, FieldKind.Text)
  let version = field("Version", "client version", FieldSemantic.Version, FieldKind.Text)
  let unknown = field("Unknown", "undocumented", FieldSemantic.Unknown, FieldKind.Text)
  let unknown = %{unknown | stats_7d: stats(None, Some(2), None)}
  let paid = event("Paid", "order.paid")
  let account_binding = EntityLink { entity_id: "ent_Account", field_id: "fld_Account", present_rows_7d: Some(100) }
  let paid = %{paid | events_7d: Some(200), account_link: Some(account_binding), fields: [money, plan]}
  let signup = actor_event("Join", "user.created", 200, 120, Some(0))
  let export = actor_event("Export", "report.exported", 120, 12, Some(100))
  let export = %{export | fields: [feature, unknown]}
  let deploy = actor_event("Deploy", "app.deployed", 140, 3, Some(1000))
  let visit = actor_event("Visit", "page.viewed", 80, 23, Some(25))
  let invite = actor_event("Invite", "user.invited", 70, 3, Some(500))
  let ignored = actor_event("Ignored", "lower.reach", 69, 0, Some(1))
  let request = event("Request", "request.completed")
  let request = %{request | fields: [duration, route, status]}
  let faults = event("Faults", "job.failed")
  let faults = %{faults | fields: [error_type, error_message], severity: Some(17)}
  let misc = event("Misc", "miscellaneous")
  let misc = %{misc | fields: [count, bytes, ratio, country, version]}
  let releases = [ReleaseVolume { release: "a", records_14d: 1000 },
    ReleaseVolume { release: "b", records_14d: 1000 }]
  let empty = ArchetypeInput { events: [], actor_history: None, error_records: None, release_volume: [] }
  let all = ArchetypeInput { events: [paid, signup, export, deploy, visit, invite, ignored, request, faults, misc],
    actor_history: history(14, 200), error_records: Some(1), release_volume: releases }
  case name do
    "empty" -> Ok(empty)
    "positive" -> Ok(all)
    "renamed" -> Ok(%{all | events: List.map(List.reverse(all.events), rename_event)})
    "negative" ->
      let account = %{account_binding | present_rows_7d: Some(99)}
      let paid = %{paid | account_link: Some(account), fields: [%{money | kind: FieldKind.Text}, plan]}
      let export = %{export | fields: [feature], severity: Some(17), events_7d: Some(101)}
      let request = %{request | fields: [
        %{duration | stats_7d: stats(None, None, Some(999))},
        %{route | semantic: FieldSemantic.Other, stats_7d: stats(None, Some(201), None)}
      ]}
      let misc = %{misc | fields: [%{count | kind: FieldKind.Text}, %{bytes | kind: FieldKind.Text},
        %{ratio | kind: FieldKind.Text}, %{country | grouping_allowed: false}, %{version | grouping_allowed: false}]}
      Ok(%{empty | events: [paid, export, request, misc], actor_history: history(13, 199), error_records: Some(0),
        release_volume: [ReleaseVolume { release: "a", records_14d: 1000 },
          ReleaseVolume { release: "a", records_14d: 2000 }, ReleaseVolume { release: "b", records_14d: 999 }]})
    "money-null-boundary" ->
      let money = %{money | stats_7d: stats(Some(0.10), None, None)}
      Ok(%{empty | events: [%{paid | fields: [money, plan]}]})
    "money-stats-missing" ->
      Ok(%{empty | events: [%{paid | fields: [%{money | stats_7d: None}, plan]}]})
    "money-distribution-boundary" ->
      Ok(%{empty | events: [%{paid | events_7d: Some(199),
        fields: [money, %{plan | stats_7d: stats(None, Some(1), None)}]}]})
    "outflow" ->
      Ok(%{empty | events: [%{paid | fields: [%{money | name: "SERVICE_FEE"}, plan]}]})
    "outflow-event" ->
      Ok(%{empty | events: [%{paid | name: "ORDER.REFUND"}]})
    "route-boundary" ->
      Ok(%{empty | events: [%{request | fields: [duration, %{route | stats_7d: stats(None, Some(201), None)}]}]})
    "funnel-shared" ->
      let different = actor_event("Wrong", "wrong entity", 100, 0, Some(5))
      let other = EntityLink { entity_id: "ent_Other", field_id: "fld_ActorWrong", present_rows_7d: Some(50) }
      Ok(%{empty | events: [signup, export, %{different | actor_link: Some(other)}], actor_history: history(14, 200)})
    "signup-small" ->
      let matching = actor_event("Name", "signup", 49, 0, None)
      let unnamed = actor_event("Heav", "first.action", 49, 49, None)
      Ok(%{empty | events: [unnamed, matching], actor_history: history(1, 49)})
    "signup-no-majority" ->
      let matching = actor_event("Name", "signup", 51, 30, None)
      Ok(%{empty | events: [matching], actor_history: history(1, 51)})
    "signup-at-50" ->
      let matching = actor_event("Name", "signup", 50, 29, None)
      let observed = actor_event("Obsrv", "first.action", 50, 30, None)
      Ok(%{empty | events: [matching, observed], actor_history: history(1, 50)})
    "signup-tie" ->
      let matching = actor_event("Name", "registration.register", 50, 30, None)
      let unnamed = actor_event("Abcd", "first.action", 50, 30, None)
      Ok(%{empty | events: [unnamed, matching], actor_history: history(1, 50)})
    "retention-days" -> Ok(%{all | actor_history: history(13, 200)})
    "retention-actors" -> Ok(%{all | actor_history: history(14, 199)})
    "feature-cardinality" ->
      let allowed = %{plan | stats_7d: stats(None, Some(2), None)}
      let excluded = %{route | stats_7d: stats(None, Some(21), None)}
      Ok(%{empty | events: [%{export | fields: [allowed, excluded, unknown]}]})
    "zero-volume" ->
      let zero_actor = EntityLink { entity_id: "ent_User", field_id: "fld_ZeroUser", present_rows_7d: Some(0) }
      let zero_account = %{account_binding | present_rows_7d: Some(0)}
      let zero = event("Zero", "zero")
      Ok(%{empty | events: [%{zero | events_7d: Some(0), actor_link: Some(zero_actor), account_link: Some(zero_account)}]})
    "throughput-fallback" ->
      let high = event("High", "highest")
      let tied_a = event("AAAA", "a")
      let tied_b = event("BBBB", "b")
      let tied_c = event("CCCC", "c")
      let missing = event("Missing", "missing")
      Ok(%{empty | events: [%{tied_c | events_7d: Some(50)}, %{high | events_7d: Some(100)},
        missing, %{tied_b | events_7d: Some(50)}, %{tied_a | events_7d: Some(50)}]})
    _ -> Err("unknown fixture scenario")
  end
end
