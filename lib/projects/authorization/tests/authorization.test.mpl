from Authorization import Role, Principal, Grant, Project, Action, authorize

# Independent fixture: one test for each of the fourteen authored §13 rows.
fn check_row(actions :: List<Action>, owner :: Bool, admin :: Bool,
  member :: Bool, viewer :: Bool) do
  for action in actions do
    for project in [OrgAccess, RestrictedAccess(NoGrant),
      RestrictedAccess(MemberGrant), RestrictedAccess(ViewerGrant)] do
      assert_eq(authorize(Membership(Owner), action, project), owner)
      assert_eq(authorize(Membership(Admin), action, project), admin)
      assert_eq(authorize(NoMembership, action, project), false)
    end
    assert_eq(authorize(Membership(Member), action, OrgAccess), member)
    assert_eq(authorize(Membership(Member), action, RestrictedAccess(NoGrant)), false)
    assert_eq(authorize(Membership(Member), action, RestrictedAccess(MemberGrant)), member)
    assert_eq(authorize(Membership(Member), action, RestrictedAccess(ViewerGrant)), viewer)
    assert_eq(authorize(Membership(Viewer), action, OrgAccess), viewer)
    assert_eq(authorize(Membership(Viewer), action, RestrictedAccess(NoGrant)), false)
    assert_eq(authorize(Membership(Viewer), action, RestrictedAccess(MemberGrant)), viewer)
    assert_eq(authorize(Membership(Viewer), action, RestrictedAccess(ViewerGrant)), viewer)
  end
end

test("01 view dashboards logs events registry drift alerts changelog") do
  check_row([ViewDashboards, ViewLogs, ViewEvents, ViewRegistry, ViewDrift,
    ViewAlerts, ViewChangelog], true, true, true, true)
end

test("02 ask in chat with ephemeral results") do
  check_row([AskEphemeralChat], true, true, true, true)
end

test("03 save chat result edit pin or revert dashboard items") do
  check_row([SaveChatResult, EditDashboardItem, PinDashboardItem, RevertDashboardItem],
    true, true, true, false)
end

test("04 review edit lock revert parser specs merge split event types") do
  check_row([ReviewParserSpec, EditParserSpec, LockParserSpec, RevertParserSpec,
    MergeEventTypes, SplitEventTypes], true, true, true, false)
end

test("05 create edit alert rules acknowledge silence incidents") do
  check_row([CreateAlertRule, EditAlertRule, AcknowledgeIncident, SilenceIncident],
    true, true, true, false)
end

test("06 dismiss drift findings and suggestions") do
  check_row([DismissDriftFinding, DismissDriftSuggestion], true, true, true, false)
end

test("07 create a personal API token limited to own role") do
  check_row([CreatePersonalApiTokenWithinOwnRole], true, true, true, true)
end

test("08 change project settings") do
  check_row([ChangeRetention, ChangeRedaction, ChangeEdgeMode, ChangeAutonomy,
    ChangeChannels, ChangeServiceMapping], true, true, false, false)
end

test("09 create rotate revoke keys and project tokens connect disconnect repos") do
  check_row([CreateIngestKey, RotateIngestKey, RevokeIngestKey, CreateProjectApiToken,
    RotateProjectApiToken, RevokeProjectApiToken, ConnectRepo, DisconnectRepo],
    true, true, false, false)
end

test("10 create project set access and grants") do
  check_row([CreateProject, SetProjectAccess, SetProjectGrants], true, true, false, false)
end

test("11 invite remove non-owner members manage teams change roles below owner") do
  check_row([InviteNonOwnerMember, RemoveNonOwnerMember, ManageTeams, ChangeRoleBelowOwner],
    true, true, false, false)
end

test("12 read audit log usage page export project data") do
  check_row([ReadAuditLog, ReadUsagePage, ExportProjectData], true, true, false, false)
end

test("13 change billing budgets caps retention add-on") do
  check_row([ChangeBilling, ChangeBudgets, ChangeCaps, ChangeRetentionAddon],
    true, false, false, false)
end

test("14 grant remove owner role delete project or organization") do
  check_row([GrantOwnerRole, RemoveOwnerRole, DeleteProject, DeleteOrganization],
    true, false, false, false)
end
