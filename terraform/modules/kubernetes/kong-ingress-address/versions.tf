terraform {
  required_version = ">= 1.9.0"

  required_providers {
    kubernetes = {
      source = "hashicorp/kubernetes"
      # 複数オブジェクトを読むと落ちる不良が 2.30.0 で修正（GH-2372）。
      version = ">= 2.30.0, < 3.0.0"
    }
  }
}
