# OVHcloud US provider (https://api.us.ovhcloud.com/1.0).
# Authenticate via environment variables (never commit credentials):
#   OVH_APPLICATION_KEY
#   OVH_APPLICATION_SECRET
#   OVH_CONSUMER_KEY
# (or OVH_CLIENT_ID and OVH_CLIENT_SECRET for OAuth2 service accounts)
provider "ovh" {
  endpoint = var.ovh_endpoint
}

# Cloudflare provider v5.
# Authenticate via environment variable (never commit credentials):
#   CLOUDFLARE_API_TOKEN
provider "cloudflare" {}
