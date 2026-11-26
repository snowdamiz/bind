terraform {
  required_version = ">= 1.9.0, < 2.0.0"

  required_providers {
    ovh = {
      source  = "ovh/ovh"
      version = "~> 2.26.0"
    }
    cloudflare = {
      source  = "cloudflare/cloudflare"
      version = "~> 5.29.0"
    }
  }

  # Optional remote state backend (Cloudflare R2 S3-compatible endpoint).
  # Keep commented for encrypted local state, or uncomment and initialize with:
  #   tofu init -backend-config=backend.hcl
  # backend "s3" {}

  # Section 15 requires state and plan files to be encrypted at rest.
  # Supply the passphrase via TF_VAR_state_encryption_passphrase (never commit it).
  encryption {
    key_provider "pbkdf2" "state_key" {
      passphrase               = var.state_encryption_passphrase
      key_length               = 32
      iterations               = 600000
      salt_length              = 32
      hash_function            = "sha512"
      encrypted_metadata_alias = "bind_staging_pbkdf2_v1"
    }

    method "aes_gcm" "state_method" {
      keys = key_provider.pbkdf2.state_key
    }

    state {
      method   = method.aes_gcm.state_method
      enforced = true
    }

    plan {
      method   = method.aes_gcm.state_method
      enforced = true
    }
  }
}
