terraform {
  required_version = ">= 1.9.0, < 2.0.0"

  required_providers {
    ovh = {
      source  = "ovh/ovh"
      version = "2.26.0"
    }
    cloudflare = {
      source  = "cloudflare/cloudflare"
      version = "5.29.0"
    }
  }

  # Preserve the historical staging encryption metadata key and parameters.
  # This does not migrate resource addresses or the historical backend.
  encryption {
    key_provider "pbkdf2" "staging" {
      passphrase               = var.state_passphrase
      key_length               = 32
      iterations               = 600000
      salt_length              = 32
      hash_function            = "sha512"
      encrypted_metadata_alias = "bind_staging_pbkdf2_v1"
    }
    method "aes_gcm" "staging" {
      keys = key_provider.pbkdf2.staging
    }
    state {
      method   = method.aes_gcm.staging
      enforced = true
    }
    plan {
      method   = method.aes_gcm.staging
      enforced = true
    }
  }
}

# Authenticate out of band (OVH_* and CLOUDFLARE_API_TOKEN).
# Do not let the environment select a different OVH region.
provider "ovh" {
  endpoint = "ovh-us"
}

provider "cloudflare" {}
