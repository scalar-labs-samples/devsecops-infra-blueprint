# variable の optional() に Terraform 1.3 以上が要る。provider は root で厳密固定する（helm = 2.17.0 /
# kubernetes = 2.36.0）。上限を置くのは、CI がこの module 単体で init して terraform test を回すため
# （tests/）。上限が無いと provider の新しいメジャーを取り、コードが変わらないまま赤くなる。
terraform {
  # module 自身の要件は optional() の 1.3。tests/ の mock_provider が 1.7 以上を要るので、CI が回す側に合わせる。
  required_version = ">= 1.7.0"

  required_providers {
    # CI は lock file の無いこの module 単体で init する。root と同じ minor に寄せ、
    # 2.x の minor 更新でコードが同じまま CI の結果が変わらないようにする。
    kubernetes = {
      source  = "hashicorp/kubernetes"
      version = "~> 2.36.0" # root は 2.36.0 に固定。kubernetes_manifest は 2.6 から GA
    }
    helm = {
      source  = "hashicorp/helm"
      version = "~> 2.17.0" # root は 2.17.0 に固定。3.x は set / values の書き方が変わる
    }
  }
}
