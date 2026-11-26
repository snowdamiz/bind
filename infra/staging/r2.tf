# Three Cloudflare R2 buckets in the guaranteed `us` jurisdiction (Sections 6, 14, 15).
#
#   - segments: durable grouped-flush ingest buffer. Intentionally has NO lifecycle
#               expiration rule so unloaded or quarantined segments can never expire
#               before the loader janitor deletes them 7 days after load completion.
#   - backups:  ClickHouse backups, pgBackRest WAL/backups, and compliance evidence.
#   - exports:  subject data exports and paid long-retention Parquet archive.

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

# Abort orphaned multipart uploads on backups and exports only; never attach a lifecycle
# configuration to segments (Sections 6 and 15).
resource "cloudflare_r2_bucket_lifecycle" "abort_incomplete_multipart" {
  for_each = var.manage_r2_buckets ? {
    backups = local.r2_bucket_names.backups
    exports = local.r2_bucket_names.exports
  } : {}

  account_id   = var.cloudflare_account_id
  bucket_name  = cloudflare_r2_bucket.staging[each.key].name
  jurisdiction = "us"

  rules = [
    {
      id      = "abort-incomplete-multipart-uploads"
      enabled = true
      conditions = {
        prefix = ""
      }
      abort_multipart_uploads_transition = {
        condition = {
          type    = "Age"
          max_age = var.r2_abort_incomplete_multipart_days * 86400
        }
      }
    }
  ]
}
