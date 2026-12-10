variable "enabled" {
  description = "kubecost のインストールを有効にするか"
  type        = bool
  default     = false
}

variable "chart_version" {
  description = "kubecost Helm chart のバージョン"
  type        = string

  validation {
    condition     = var.chart_version != ""
    error_message = "chart_version に空文字が指定されています。terraform.tfvars の helm_charts.kubecost.version を確認してください。"
  }
}

variable "namespace" {
  description = "kubecost をデプロイする Namespace"
  type        = string
  default     = "kubecost"
}

variable "cluster_id" {
  description = "global.clusterId。契約①の platform.kubernetes.name を渡す。"
  type        = string
}

variable "storage_class" {
  description = "localStore PVC の StorageClass。契約①の platform.storage_class を渡す。bound 後の PVC は immutable なので、変えると helm upgrade が落ち続ける。"
  type        = string
}

variable "set_values" {
  description = "helm set で渡す値（キーは chart の values パス）。クラウド・環境固有の値に使う。"
  type        = map(string)
  default     = {}
}

variable "service_account_annotations" {
  description = "finopsagent の ServiceAccount のアノテーション（IRSA / Workload Identity 用）"
  type        = map(string)
  default     = {}
}

variable "extra_values_files" {
  description = "追加の values ファイル。[values-<cloud>.yaml, values-<env>.yaml] の順（環境別が後勝ち）。"
  type        = list(string)
  default     = []
}

variable "kong_gateway" {
  description = "UI を Kong + Keycloak で公開する設定。null なら公開しない（port-forward のみ）。subdomain は Kyverno が hostname を <subdomain>.<base_domain> に限定・注入する割り当て値、external_url はブラウザが開く URL（redirect_uri になり、末尾に / を付けたものを Keycloak の redirectUris と完全一致させる）、allowed_cidrs は ip-restriction の許可元、oidc_issuer は Kong → Keycloak の cluster 内 URL、oidc_external_issuer はトークンの iss（Keycloak の --hostname 由来）。"
  type = object({
    subdomain            = string
    external_url         = string
    allowed_cidrs        = list(string)
    oidc_issuer          = string
    oidc_external_issuer = string
    gateway_namespace    = optional(string, "kong")
  })
  default = null

  validation {
    condition     = var.kong_gateway == null ? true : can(regex("^[a-z0-9]([-a-z0-9]*[a-z0-9])?$", var.kong_gateway.subdomain))
    error_message = "kong_gateway.subdomain は RFC1123 準拠のラベル（小文字英数字とハイフン）で指定してください。"
  }

  validation {
    condition = var.kong_gateway == null ? true : alltrue([
      for u in [var.kong_gateway.external_url, var.kong_gateway.oidc_issuer, var.kong_gateway.oidc_external_issuer] :
      can(regex("^https?://[^/]+(/[^/]+)*$", u))
    ])
    error_message = "kong_gateway.external_url / oidc_issuer / oidc_external_issuer は http(s):// で始まり、末尾に / を付けない URL で指定してください（redirect_uri は external_url に / を足して組み、issuer と照合される）。"
  }

  # 空だと ip-restriction の allow が空になり、プラグインが config を拒否する（または全拒否になる）。
  validation {
    condition     = var.kong_gateway == null ? true : length(var.kong_gateway.allowed_cidrs) > 0
    error_message = "kong_gateway.allowed_cidrs が空です。UI に届かせてよい送信元 CIDR を 1 つ以上指定してください。"
  }

  # cidrhost だけではホストビットの立った CIDR と IPv6 を通す。IPv4 の正規形だけを受ける。
  # /0 は ip-restriction を無効にするのと同じなので受けない。
  validation {
    condition = var.kong_gateway == null ? true : alltrue([
      for c in var.kong_gateway.allowed_cidrs :
      try(
        can(regex("^[0-9]{1,3}(\\.[0-9]{1,3}){3}/([1-9]|[12][0-9]|3[0-2])$", c))
        && c == "${cidrhost(c, 0)}/${split("/", c)[1]}",
        false
      )
    ])
    error_message = "kong_gateway.allowed_cidrs は IPv4 CIDR をホストビットを立てずに指定してください（例: 203.0.113.5/32）。/0 は指定できません。"
  }
}

variable "oidc_client_id" {
  description = "Keycloak の client 名。Kong の audience_required と roles_claim のパスに使う。realm-config/clients/kong-kubecost.yaml.tpl の clientId、Vault secret/<env>/kong-oidc-kubecost の client_id と同じ値にする（食い違うとログインが失敗する）。"
  type        = string
  default     = "kong-kubecost"
}

variable "admin_role" {
  description = "UI を開ける client ロール名。realm-config/clients/kong-kubecost.yaml.tpl の roles.client に定義したものと同じ値にする。"
  type        = string
  default     = "kubecost-admin"
}

variable "secret_store_name" {
  description = "ExternalSecret が参照する ClusterSecretStore の名前。呼び出し元から module.kubernetes_vault.secret_store_name を渡すこと。"
  type        = string
  default     = ""
}

variable "secret_store_ready" {
  description = "secret_store_name が指す ClusterSecretStore が実際に解決可能か。ESO と vault モジュールの両方が有効な場合のみ true にすること。false のまま kong_gateway を渡すと plan で止まる。"
  type        = bool
  default     = false
}

variable "vault_secret_prefix" {
  description = "Vault シークレットパスのプレフィックス（例: test）。secret/<prefix>/kong-oidc-kubecost の client_id / client_secret を読む。"
  type        = string
  default     = ""
}
