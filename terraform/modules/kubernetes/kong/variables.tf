variable "enabled" {
  description = "Kong Operator のインストールを有効にするか"
  type        = bool
}

variable "chart_version" {
  description = "Kong Operator Helm chart のバージョン"
  type        = string
}

variable "extra_values_files" {
  description = "環境固有の Helm values ファイルパスのリスト（例: values-staging.yaml）"
  type        = list(string)
  default     = []
}

variable "pod_labels" {
  description = "Pod に付けるラベル（Kyverno require-labels の team / env）。app は chart と KGO が付けるので渡さない（selector に使われている）。"
  type        = map(string)
  default     = {}
}

variable "node_pool" {
  description = "この namespace を乗せるノードプール（app または scalar）。指定すると namespace にラベル example.io/node-pool が付き、Kyverno（modules/kubernetes/kyverno）が nodeSelector / toleration の注入・resource limits の検査・Job / CronJob の退避の抑止を行う。null（既定）なら付けず、何も効かない。ラベルのキーと値は Kyverno 側のポリシーと同じ。"
  type        = string
  default     = null

  validation {
    condition     = var.node_pool == null || contains(["app", "scalar"], coalesce(var.node_pool, "-"))
    error_message = "node_pool は app か scalar にするか、指定しない（null）こと。"
  }
}

variable "namespace_labels" {
  description = "kong namespace に足すラベル。AWS は elbv2.k8s.aws/pod-readiness-gate-inject = enabled（AWS Load Balancer Controller が TargetGroupBinding の対象 Pod に readiness gate を足し、ターゲットグループで healthy になるまで Pod を Ready にしない）。node_pool のラベル（example.io/node-pool）とは別に足される。"
  type        = map(string)
  default     = {}
}
