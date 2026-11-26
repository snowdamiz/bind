# Three Cloudflare R2 buckets in the guaranteed `us` jurisdiction (Sections 6, 14, 15;
# https://developers.cloudflare.com/changelog/post/2026-08-17-r2-us-jurisdiction/).
#
#   - segments: durable grouped-flush ingest buffer. MUST have NO object-expiration
#               lifecycle rule so unloaded or quarantined segments can never expire
#               before the loader janitor deletes them 7 days after load completion.
#   - backups:  ClickHouse backups, pgBackRest WAL/backups, and compliance evidence.
#   - exports:  subject data exports and paid long-retention Parquet archive.
#
# No `cloudflare_r2_bucket_lifecycle` resource is declared here:
#   1. R2 applies a documented default 7-day abort rule for incomplete multipart uploads
#      on new buckets (https://developers.cloudflare.com/r2/buckets/object-lifecycles/),
#      so managing a 7-day abort rule in OpenTofu is redundant.
#   2. `cloudflare/cloudflare` v5.29.0 rejects `jurisdiction = "us"` on
#      `cloudflare_r2_bucket_lifecycle` (its schema only allows default/eu/fedramp).
#   3. Imported T0.4.1 buckets and staging host acceptance must still verify lifecycle
#      rules out-of-band, specifically enforcing that `segments` has no object-expiration
#      rules (see README.md).

resource "cloudflare_r2_bucket" "staging" {
  for_each = var.manage_r2_buckets ? local.r2_bucket_names : {}

  account_id    = var.cloudflare_account_id
  name          = each.value
  jurisdiction  = "us"
  location      = var.r2_location_hint
  storage_class = "Standard"

  lifecycle {
    prevent_destroy = true
    # Location hints are honored only on initial creation; ignoring post-creation hint
    # changes prevents forced bucket replacement when importing buckets created in T0.4.1.
    ignore_changes = [location]
  }
}
