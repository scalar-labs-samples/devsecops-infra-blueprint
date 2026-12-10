terraform {
  required_version = "= 1.14.8"

  required_providers {
    google = {
      source  = "hashicorp/google"
      version = "= 7.46.2"
    }
    helm = {
      source  = "hashicorp/helm"
      version = "= 2.17.0"
    }
    kubernetes = {
      source  = "hashicorp/kubernetes"
      version = "= 2.36.0"
    }
    http = {
      source  = "hashicorp/http"
      version = "= 3.6.0"
    }
    vault = {
      source  = "hashicorp/vault"
      version = "= 4.8.0"
    }
    null = {
      source  = "hashicorp/null"
      version = "= 3.3.0"
    }
    external = {
      source  = "hashicorp/external"
      version = "= 2.3.4"
    }
    kubectl = {
      source  = "gavinbunney/kubectl"
      version = "= 1.14.0"
    }
  }
}
