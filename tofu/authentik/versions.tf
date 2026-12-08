terraform {
  required_version = ">= 1.9.0"

  required_providers {
    authentik = {
      source = "goauthentik/authentik"
      # renovate: datasource=terraform-provider depName=goauthentik/authentik
      version = "2026.11.0"
    }
    kubernetes = {
      source  = "hashicorp/kubernetes"
      version = "3.6.0"
    }
  }

  # No backend block: tofu-controller injects one from
  # Terraform.spec.backendConfig.customConfiguration.
}
