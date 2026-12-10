# extra_values_files の validation が他の変数（var.enabled / var.helm_deploy）を参照するため
# Terraform 1.9 以上が要る。provider は root で厳密固定するので下限のみ宣言する。
terraform {
  required_version = ">= 1.9.0"

  required_providers {
    kubernetes = {
      source  = "hashicorp/kubernetes"
      version = ">= 2.6.0, < 3.0.0" # kubernetes_manifest が GA になった版。root は 2.36.0 に固定
    }
    helm = {
      source  = "hashicorp/helm"
      version = ">= 2.0.0, < 3.0.0"
    }
    http = {
      source  = "hashicorp/http"
      version = ">= 3.0.0"
    }
    external = {
      source  = "hashicorp/external"
      version = ">= 2.0.0"
    }
    null = {
      source  = "hashicorp/null"
      version = ">= 3.0.0"
    }
  }
}
