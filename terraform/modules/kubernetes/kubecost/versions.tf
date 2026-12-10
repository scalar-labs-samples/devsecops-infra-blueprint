terraform {
  required_version = ">= 1.9.0"

  required_providers {
    # set / postrender をブロックで書いている（helm 3 は属性になり、この書き方は読めない）。
    helm = {
      source  = "hashicorp/helm"
      version = ">= 2.0.0, < 3.0.0"
    }
    kubernetes = {
      source  = "hashicorp/kubernetes"
      version = ">= 2.30.0, < 3.0.0"
    }
  }
}
