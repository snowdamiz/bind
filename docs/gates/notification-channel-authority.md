# T8.4 notification channel authority

## Channel settings

The `bind_api` caller sets `bind.org_id`, `bind.project_id`, and the authenticated `bind.user_id` locally on the borrowed connection. Project members can list channel metadata for an organization-visible project. Restricted projects allow owners and admins. Only owners and admins can change channels or severity defaults. PostgreSQL checks membership and project access on each call and records settings changes in the audit log. [Product roles](../plan/13-product-surface.md) · [Mesh adapter](../../services/worker/notifications/channels/notification_channels.mpl)

| Mesh function | Contract |
| --- | --- |
| `list_notification_channels` | Returns configured channel IDs, transport, effective status, and assigned severities. |
| `create_notification_channel` | Takes a caller-generated `ProjectChannelId` and a `ChannelSetup`. Use `chn_` followed by 1–64 ASCII letters or digits. Replay the same ID and setup to recover a `duplicate` receipt. A different address or transport for the same ID returns `channel_conflict`. |
| `set_notification_channel_enabled` | Disables a channel or restores its effective status. Re-enabling repeats the eligibility checks. |
| `set_notification_channel_defaults` | Replaces the project's default IDs for one severity. An empty list clears that severity's defaults. Each ID must belong to the project. |

A configured email channel becomes `active` if the address matches a verified identity of exactly one account with project access at creation. The channel keeps that account and address. When either the membership or verification no longer qualifies, the channel reports `recipient_unavailable`. Addresses without a qualifying account are `confirmation_required`. Slack and webhook entries are `setup_required`. The settings API exposes neither confirmation nor transport activation. [Channel setup](../plan/12-alerts.md#three-channels-at-launch)

Metadata receipts and audit rows omit email addresses and credentials. PostgreSQL forces project-scoped row-level security and grants neither runtime role direct access to channel storage. The protected channel table reserves columns for ChaCha20-Poly1305 ciphertext. Those columns have no runtime read or write path, and the presence of ciphertext leaves Slack and webhook entries pending. A project tombstone blocks operations through the outbox's deletion epoch check. Physical project removal cascades to channels, defaults, and the reserved ciphertext columns. [Migration](../../db/migrations/postgres/20261127075000_notification_channel_authority.up.sql) · [Privacy and deletion](../plan/14-privacy-security-compliance.md)

## Evaluator and drain contract

On the scoped evaluator transaction, call `select_notification_channels(conn, project_id, severity, explicit)` before enqueueing. A nonempty explicit list takes precedence over the defaults for that severity. In either list, selection emits each active channel ID once and skips missing, disabled, and pending channels. An explicit or configured list with zero eligible entries yields an empty selection. Handle `SelectionDenied` as a failed selection.

When the explicit list and severity defaults are empty, each current organization owner can supply one verified email. The resolver chooses the first valid verified identity by provider and subject, then deduplicates shared addresses. The derived `chn_owner_` ID is stable for that owner and project. Lookup resolves it against current ownership and verification. If no owner qualifies, selection returns an empty list. Quota's organization-wide recipient policy belongs to its caller. [Selection and owner defaults](../plan/12-alerts.md)

Each selected `ProjectChannelTarget` contains a `ProjectChannelId` and `ChannelTransport`. Put `channel_id.value` and `channel_transport_name(transport)` in the existing `NotificationMessage`. Enqueue on the same connection as the incident observation and evaluator state update. The outbox derives its existing message key from the selected ID. Keep email addresses, URLs, and keys out of the payload.

The trusted drain receives the channel ID and transport in its claim receipt. Resolve that pair with `lookup_notification_channel` in the claimed project's scope on every attempt. An active email returns `EmailRecipient`. `ChannelUnavailable` carries the reason when the target can't be used, including `not_found`, `disabled`, `channel_transport_conflict`, and `project_authority_changed`. A provider request requires both an eligible lookup and successful outbox authorization for the lease. The drain can record a permanent failure before authorization with the existing `dead` outcome. [Outbox receipts](notification-outbox.md#claim-authorize-and-finish)

## Verification

Run from the repository root with the compiler and runtime built from the Mesh pin.

```sh
MESHC=/path/to/meshc MESH_RT_LIB_PATH=/path/to/libmesh_rt.a \
  PG_BINDIR=/path/to/postgresql/bin services/worker/notifications/channels/tests/verify.py
```

The native gate passed with Mesh `61f423a8a32eff8ab929df84c10411b17e5ff088` and PostgreSQL 17.11. It covers the migration chain and rollback, database grants and read/write authority, stable creation and outbox replay, state and default selection, membership and verification revocation, credential privacy, and project deletion racing with lookup. The fixtures use local PostgreSQL and synthetic data. [Executable gate](../../services/worker/notifications/channels/tests/verify.py)

The trusted worker runs the scoped email drain. The channel settings routes, scheduled evaluator integration, outside-address confirmation, Slack OAuth and delivery, and webhook address validation, signing, and delivery remain open. [Email drain gate](alert-email-drain.md)
