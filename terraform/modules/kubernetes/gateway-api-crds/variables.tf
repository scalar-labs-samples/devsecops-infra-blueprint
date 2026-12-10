variable "enabled" {
  description = "Gateway API CRD の適用を有効にするか（kong-operator が無効な環境では不要）"
  type        = bool
}

variable "gateway_api_version" {
  description = "Kubernetes Gateway API（standard channel）のバージョン。Helm は CRD を helm install 時にしか入れず upgrade では更新しないため、kong-operator chart 同梱の CRD が古いまま残ることがある。正式リリースの CRD を明示的に上書きして常に最新化する"
  type        = string

  validation {
    condition     = can(regex("^[0-9]+\\.[0-9]+\\.[0-9]+$", var.gateway_api_version))
    error_message = "gateway_api_version は 'v' を付けず 'X.Y.Z' 形式で指定してください（例: \"1.6.0\"）。GitHub リリースタグをそのままコピーすると 'v1.6.0' になり URL が壊れます。"
  }
}

variable "kubeconfig_path" {
  description = "CRD適用のkubectl applyに使用するkubeconfigファイルのパス。呼び出し元で生成して渡す。"
  type        = string
}
