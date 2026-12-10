variable "enabled" {
  description = "Keycloak のインストールを有効にするか"
  type        = bool
}

variable "chart_version" {
  description = "Keycloak Helm chart のバージョン"
  type        = string
}

variable "app_db_address" {
  description = "app-db の RDS ホスト名（ポートなし）"
  type        = string
}

variable "app_db_port" {
  description = "app-db の RDS ポート番号"
  type        = number
}

variable "data_subnet_cidrs" {
  description = "データサブネット CIDR のリスト（NetworkPolicy の RDS egress 制限に使用）"
  type        = list(string)
}

variable "vault_secret_prefix" {
  description = "Vault シークレットパスのプレフィックス（例: test, staging）"
  type        = string
}

variable "kong_gateway" {
  description = "Kong 共有 Gateway への接続設定。null なら接続しない（test 等のデフォルト）。subdomain は Kyverno restrict-httproute-hostname が hostname を <subdomain>.<base_domain> に限定するための割り当て値で、必須。require_auth=true にすると当該 namespace の全 HTTPRoute に OIDC プラグイン注釈が必須になる（Kyverno require-httproute-auth-plugin）。"
  type = object({
    subdomain    = string
    require_auth = optional(bool, false)
  })
  default = null
}

variable "extra_values_files" {
  description = "追加の環境固有 Helm values ファイルパスのリスト。基本値の上に重ねて適用される。このモジュールは values-test.yaml を常に適用するため、staging / production では values-test.yaml の設定（1レプリカ等）を上書きするファイルを必ず指定すること。"
  type        = list(string)
  default     = []
}

variable "keycloak_external_url" {
  description = "Keycloak --hostname に設定する外部URL。extra_values_files 内で $${KEYCLOAK_EXTERNAL_URL} を参照している場合、空文字のままだと --hostname= （値なし）に展開されKeycloakのOIDC discoveryが壊れるため、参照する場合は必ず指定すること。参照しない環境（例: test）ではデフォルトの空文字のままでよい。"
  type        = string
  default     = ""
}

variable "secret_store_name" {
  description = "ExternalSecret が参照する ClusterSecretStore の名前。呼び出し元から module.kubernetes_vault.secret_store_name を渡すこと。"
  type        = string
  default     = "vault-backend"

  validation {
    condition     = can(regex("^[a-z0-9]([-a-z0-9]*[a-z0-9])?$", var.secret_store_name))
    error_message = "secret_store_name は RFC1123 準拠の名前（小文字英数字とハイフン）である必要があります。"
  }
}

variable "secret_store_ready" {
  description = "secret_store_name が指す ClusterSecretStore が実際に解決可能か。ESO と vault モジュールの両方が有効な場合のみ true にすること。false のまま設定すると ExternalSecret が secret_store_name を解決できず Keycloak が起動失敗する。"
  type        = bool
}

variable "oidc_client_namespaces" {
  description = "Keycloak へ backchannel（discovery / token / JWKS）で直接到達させる namespace。auth namespace は deny-all のため、ここに挙げた namespace だけが 8080 へ通る。アプリ本体が OIDC RP になる構成でのみ必要（Kong の openid-connect plugin に認証させる構成では不要）。Keycloak は --proxy-headers=xforwarded で起動しているため、ここに挙げた namespace は Keycloak が記録するクライアント IP（X-Forwarded-For）を詐称できる位置に入る。Kong 以外を足すときはこのトレードオフを承知の上で足すこと"
  type        = list(string)
  default     = []
}

variable "admin_console_url" {
  description = "--hostname-admin に渡す Admin Console の URL。Admin Console の画面はこの URL で組み立てられるため、port-forward 先と一致していないと開けない。keycloak-config-cli の master_frontend_url（master realm の frontendUrl）とも同じ値である必要がある（ズレると Admin Console のオリジンと frontendUrl が食い違い、CSP frame-src 'self' で iframe が塞がる）。そのため呼び出し側は 2 つのモジュールへ別々に書かず、この値を admin_console_url output 経由で config-cli へ渡すこと。--hostname-admin を付けるのは外部公開する環境（kong_gateway を渡す環境）だけなので、その場合に必須。公開しない環境は既定の空文字でよい"
  type        = string
  default     = ""

  validation {
    condition     = var.admin_console_url == "" || can(regex("^https?://[A-Za-z0-9]([A-Za-z0-9.-]*[A-Za-z0-9])?(:[0-9]+)?$", var.admin_console_url))
    error_message = "admin_console_url は絶対 URL（スキーム + ホスト、パス無し）で指定してください（例: http://localhost:8080）。"
  }
}

variable "manage_httproute" {
  description = "Keycloak の HTTPRoute（keycloak-realms）を Terraform で作るか。ArgoCD がマニフェストを持つ環境（staging）では false のままにする。二重所有を避けるための明示スイッチ"
  type        = bool
  default     = false
}

variable "realm_name" {
  description = "HTTPRoute で公開する realm 名（/realms/<realm_name> だけをルートする）。manage_httproute = true のときに必須"
  type        = string
  default     = ""
}

variable "pod_labels" {
  description = "Pod に付けるラベル（Kyverno require-labels の team / env）。app はモジュールが付ける。"
  type        = map(string)
  default     = {}
}
