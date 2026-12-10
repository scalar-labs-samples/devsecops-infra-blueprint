variable "enabled" {
  description = "External Secrets Operator のインストールを有効にするか"
  type        = bool
}

variable "chart_version" {
  description = "External Secrets Helm chart のバージョン"
  type        = string
}

variable "kubeconfig_path" {
  description = "ESO CRD bundleのkubectl apply に使用するkubeconfigファイルのパス。呼び出し元で生成して渡す。"
  type        = string
}

variable "extra_values_files" {
  description = "追加の環境固有 Helm values ファイルパスのリスト（例: values-staging.yaml）。基本値の上に重ねて適用される。"
  type        = list(string)
  default     = []
}

variable "service_account_annotations" {
  description = "ESO ServiceAccount に付与するアノテーション。AWS IRSA の場合は eks.amazonaws.com/role-arn を指定。クラウド非依存のため map(string) で受け取る。"
  type        = map(string)
  default     = {}
}

variable "pod_labels" {
  description = "Pod に付けるラベル（Kyverno require-labels の team / env）。app はモジュールが付ける。"
  type        = map(string)
  default     = {}
}
