terraform {
  # variables.tf の node_provisioner の validation が別の変数を参照する（Terraform 1.9 以降）。
  required_version = ">= 1.9.0"

  # root は helm 2.17.0 / kubernetes 2.36.0 に固定。tftest を root と同じ major で回すため 3.x を除く。
  required_providers {
    helm = {
      source  = "hashicorp/helm"
      version = ">= 2.0.0, < 3.0.0"
    }
    kubernetes = {
      source  = "hashicorp/kubernetes"
      version = ">= 2.0.0, < 3.0.0"
    }
  }
}
