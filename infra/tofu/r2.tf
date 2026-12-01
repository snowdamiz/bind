# All three staging buckets are managed, including those created by the
# founder (import first). A location hint is not a residency guarantee.
locals {
  r2_bucket_names = {
    for role in ["segments", "backups", "exports"] : role => "${var.r2_bucket_prefix}-${role}"
  }
}

resource "cloudflare_r2_bucket" "staging" {
  for_each = local.r2_bucket_names

  account_id    = var.cloudflare_account_id
  name          = each.value
  jurisdiction  = "us"
  location      = var.r2_location_hint
  storage_class = "Standard"

  lifecycle {
    prevent_destroy = true
    # A location hint is only honored when the bucket is first created.
    ignore_changes = [location]
  }
}

# Do not declare cloudflare_r2_bucket_lifecycle: the pinned provider rejects
# jurisdiction us on that resource. The owner must audit all three buckets
# externally before host acceptance and DNS publication. No segment object
# may expire before the janitor's seven-day delay after load completion.
