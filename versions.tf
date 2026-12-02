terraform {
  # Write-only arguments (password_wo, secret_string_wo) and ephemeral passwords: no
  # database password reaches the state or a plan.
  required_version = ">= 1.11"

  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = ">= 6.20"
    }
    random = {
      source  = "hashicorp/random"
      version = ">= 3.7"
    }
  }
}
