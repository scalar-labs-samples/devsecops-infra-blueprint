variable "enabled" {
  description = "Vault プロバイダーリソース（KV エンジン / 認証バックエンド / ポリシー）を作成するか。Vault Pod が起動・初期化済みの場合のみ true にすること。"
  type        = bool
  default     = false
}

variable "environment" {
  description = "環境名（例: staging, test）。Vault ポリシーのパスを環境単位に限定するために使用する。"
  type        = string
}

variable "eso_service_account_name" {
  description = "ESO の ServiceAccount 名（ESO Helm chart のデフォルトは 'external-secrets'。バージョンアップ時は kubectl get sa -n external-secrets で確認すること）"
  type        = string
  default     = "external-secrets"
}

variable "eso_namespace" {
  description = "ESO の namespace"
  type        = string
  default     = "external-secrets"
}

variable "enable_plan_policy" {
  description = "gitlab-ci-plan-policy（読み取り専用の plan(refresh) 用ポリシー）を作成するか。このポリシーを参照する role は各クラウドの modules/{cloud}/vault-auth が作る plan 用 role のみのため、var.enabled だけで無条件作成すると「どの role からも参照されない read-only policy」が生え、未対応クラウドでも `vault policy read gitlab-ci-plan-policy` が通って分離済みに見える。plan/apply の role 分離に対応したクラウドの呼び出し元だけ true を渡すこと（現状 GCP・AWS が渡す。Azure は modules/azure/vault-auth の新設時に対応する:）。"
  type        = bool
  default     = false
}
