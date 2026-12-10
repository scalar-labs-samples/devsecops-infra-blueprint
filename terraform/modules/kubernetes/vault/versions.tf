terraform {
  # 使っている機能の下限: tests/ の mock_provider（1.7）。precondition の strcontains は 1.5。
  # 全 root は = 1.14.8 で固定している。
  required_version = ">= 1.7.0"

  required_providers {
    helm = {
      source = "hashicorp/helm"
      # helm_release の set ブロックを使う。3.x で set は属性（リスト）に変わるため 2.x に留める
      version = ">= 2.0.0, < 3.0.0"
    }
    kubernetes = {
      source = "hashicorp/kubernetes"
      # kubernetes_namespace だけを使う（2.x 以前からある資源で、版に依る属性を使っていない）
      version = ">= 2.0.0, < 3.0.0"
    }
    null = {
      source = "hashicorp/null"
      # null_resource（triggers / local-exec）だけを使う
      version = ">= 3.0.0"
    }
  }
}
