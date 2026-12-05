pub type Role do
  Owner
  Admin
  Member
  Viewer
end

# Organization membership already resolved for the target organization.
pub type Principal do
  NoMembership
  Membership(Role)
end

# The nominated grant already resolved for this principal and project,
# whether the nomination was direct or through an organization team.
pub type Grant do
  NoGrant
  MemberGrant
  ViewerGrant
end

pub type Project do
  OrgAccess
  RestrictedAccess(Grant)
end

pub type Action do
  ViewDashboards
  ViewLogs
  ViewEvents
  ViewRegistry
  ViewDrift
  ViewAlerts
  ViewChangelog
  AskEphemeralChat
  SaveChatResult
  EditDashboardItem
  PinDashboardItem
  RevertDashboardItem
  ReviewParserSpec
  EditParserSpec
  LockParserSpec
  RevertParserSpec
  MergeEventTypes
  SplitEventTypes
  CreateAlertRule
  EditAlertRule
  AcknowledgeIncident
  SilenceIncident
  DismissDriftFinding
  DismissDriftSuggestion
  CreatePersonalApiTokenWithinOwnRole
  ChangeRetention
  ChangeRedaction
  ChangeEdgeMode
  ChangeAutonomy
  ChangeChannels
  ChangeServiceMapping
  CreateIngestKey
  RotateIngestKey
  RevokeIngestKey
  CreateProjectApiToken
  RotateProjectApiToken
  RevokeProjectApiToken
  ConnectRepo
  DisconnectRepo
  CreateProject
  SetProjectAccess
  SetProjectGrants
  InviteNonOwnerMember
  RemoveNonOwnerMember
  ManageTeams
  ChangeRoleBelowOwner
  ReadAuditLog
  ReadUsagePage
  ExportProjectData
  ChangeBilling
  ChangeBudgets
  ChangeCaps
  ChangeRetentionAddon
  GrantOwnerRole
  RemoveOwnerRole
  DeleteProject
  DeleteOrganization
end

pub fn authorize(principal :: Principal, action :: Action, project :: Project) -> Bool do
  # Section 13's single action-to-role-set table, with columns in plan order.
  let (owner, admin, member, viewer) = case action do
    ViewDashboards -> (true, true, true, true)
    ViewLogs -> (true, true, true, true)
    ViewEvents -> (true, true, true, true)
    ViewRegistry -> (true, true, true, true)
    ViewDrift -> (true, true, true, true)
    ViewAlerts -> (true, true, true, true)
    ViewChangelog -> (true, true, true, true)
    AskEphemeralChat -> (true, true, true, true)
    SaveChatResult -> (true, true, true, false)
    EditDashboardItem -> (true, true, true, false)
    PinDashboardItem -> (true, true, true, false)
    RevertDashboardItem -> (true, true, true, false)
    ReviewParserSpec -> (true, true, true, false)
    EditParserSpec -> (true, true, true, false)
    LockParserSpec -> (true, true, true, false)
    RevertParserSpec -> (true, true, true, false)
    MergeEventTypes -> (true, true, true, false)
    SplitEventTypes -> (true, true, true, false)
    CreateAlertRule -> (true, true, true, false)
    EditAlertRule -> (true, true, true, false)
    AcknowledgeIncident -> (true, true, true, false)
    SilenceIncident -> (true, true, true, false)
    DismissDriftFinding -> (true, true, true, false)
    DismissDriftSuggestion -> (true, true, true, false)
    CreatePersonalApiTokenWithinOwnRole -> (true, true, true, true)
    ChangeRetention -> (true, true, false, false)
    ChangeRedaction -> (true, true, false, false)
    ChangeEdgeMode -> (true, true, false, false)
    ChangeAutonomy -> (true, true, false, false)
    ChangeChannels -> (true, true, false, false)
    ChangeServiceMapping -> (true, true, false, false)
    CreateIngestKey -> (true, true, false, false)
    RotateIngestKey -> (true, true, false, false)
    RevokeIngestKey -> (true, true, false, false)
    CreateProjectApiToken -> (true, true, false, false)
    RotateProjectApiToken -> (true, true, false, false)
    RevokeProjectApiToken -> (true, true, false, false)
    ConnectRepo -> (true, true, false, false)
    DisconnectRepo -> (true, true, false, false)
    CreateProject -> (true, true, false, false)
    SetProjectAccess -> (true, true, false, false)
    SetProjectGrants -> (true, true, false, false)
    InviteNonOwnerMember -> (true, true, false, false)
    RemoveNonOwnerMember -> (true, true, false, false)
    ManageTeams -> (true, true, false, false)
    ChangeRoleBelowOwner -> (true, true, false, false)
    ReadAuditLog -> (true, true, false, false)
    ReadUsagePage -> (true, true, false, false)
    ExportProjectData -> (true, true, false, false)
    ChangeBilling -> (true, false, false, false)
    ChangeBudgets -> (true, false, false, false)
    ChangeCaps -> (true, false, false, false)
    ChangeRetentionAddon -> (true, false, false, false)
    GrantOwnerRole -> (true, false, false, false)
    RemoveOwnerRole -> (true, false, false, false)
    DeleteProject -> (true, false, false, false)
    DeleteOrganization -> (true, false, false, false)
  end

  case principal do
    NoMembership -> false
    Membership(Owner) -> owner
    Membership(Admin) -> admin
    Membership(Member) -> case project do
      OrgAccess -> member
      RestrictedAccess(MemberGrant) -> member
      RestrictedAccess(ViewerGrant) -> viewer
      RestrictedAccess(NoGrant) -> false
    end
    Membership(Viewer) -> case project do
      OrgAccess -> viewer
      RestrictedAccess(MemberGrant) -> viewer
      RestrictedAccess(ViewerGrant) -> viewer
      RestrictedAccess(NoGrant) -> false
    end
  end
end
