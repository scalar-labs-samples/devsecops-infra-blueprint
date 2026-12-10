variable "enabled" {
  description = "keycloak-config-cli Job の実行を有効にするか（Keycloak Helm install が有効な環境でのみ true にすること）"
  type        = bool
}

variable "environment" {
  description = "対象環境名。realm-config/base/<environment>.yaml.tpl を読み込む"
  type        = string

  validation {
    condition     = contains(["test", "staging"], var.environment)
    error_message = "environment は \"test\" または \"staging\" のいずれかを指定すること。"
  }
}

variable "clients" {
  description = "この環境で使う client 部品の名前（realm-config/clients/<名前>.yaml.tpl）。共通部分（base）にこの部品の client / ロール / グループが足されて 1 枚の realm になる。選ばなかった部品の *_URL は要求されない。一度選んだ部品を外すと、keycloak-config-cli の remote-state により Keycloak 側の client / ロールも apply で削除される（手で作ったものは消えない）。グループだけは、base に groups が無い環境（test）では外しても残る"
  type        = list(string)
  default     = []
  nullable    = false

  validation {
    condition     = alltrue([for c in var.clients : can(regex("^[a-z0-9][a-z0-9-]*$", c)) && fileexists("${local.realm_client_parts_dir}/${c}.yaml.tpl")])
    error_message = "clients に存在しない部品名が含まれています。realm-config/clients/<名前>.yaml.tpl があるものだけを指定してください（ファイル名は小文字・数字・ハイフンのみ）。"
  }

  validation {
    condition     = length(distinct(var.clients)) == length(var.clients)
    error_message = "clients に同じ部品名が重複しています（同じ client が realm に 2 回入るため）。"
  }
}

variable "client_parts_dir" {
  description = "client 部品を読むディレクトリ。null ならモジュール内の realm-config/clients。tests/realm.tftest.hcl が壊れた部品（tests/fixtures/clients）に差し替えるためだけにあり、環境からは渡さない"
  type        = string
  default     = null
}

variable "namespace" {
  description = "Keycloak がデプロイされている namespace。modules/kubernetes/keycloak の namespace output を渡すこと（文字列の default 任せだと namespace の作成を待つ依存が付かない）"
  type        = string
  default     = "auth"
}

variable "keycloak_service_name" {
  description = "Keycloak Service名（terraform/modules/kubernetes/keycloak の service_name output）"
  type        = string
}

variable "keycloak_pod_label_selector" {
  description = "Keycloak Pod のラベル（terraform/modules/kubernetes/keycloak の pod_label_selector output）"
  type        = map(string)
}

variable "image" {
  description = "adorsys/keycloak-config-cli のイメージ参照。master-realm管理者権限で動くJobのため、digest（@sha256:...）を必ず含めること"
  type        = string

  # description の「必ず含めること」を plan で強制する。タグだけの指定は Docker Hub 側で
  # 中身を差し替えられるため、master realm 管理者権限で動く Job では受け付けない。
  # 呼び出し側（aws/test・aws/staging・gcp/test）の tfvars は全てここを通る。
  validation {
    condition     = can(regex("^[^@]+@sha256:[0-9a-f]{64}$", var.image))
    error_message = "image は digest 付き（<repository>:<tag>@sha256:<64桁の16進>）で指定すること。タグのみの指定は許可しない。"
  }
}

variable "vault_secret_prefix" {
  description = "Vault シークレットパスのプレフィックス（例: staging / test）。kong-kubecost の client_secret（ESO）の取得に使用。kong_kubecost_client_secret_enabled = true のとき空だと plan が止まる（kong-grafana は modules/kubernetes/kong-oidc-grafana が別途持つ）"
  type        = string
  default     = ""
}

variable "kong_grafana_client_secret_enabled" {
  description = "true にすると kong-grafana Client の secret（kong_grafana_secret_name の Secret）を Job に渡す（staging専用）。Secret 自体は modules/kubernetes/kong-oidc-grafana が auth ns 専用の SecretStore で同期するため、呼び出し側はそのモジュールも enabled = true にすること。clients に \"kong-grafana\" を選ぶ環境でだけ true にする（食い違うと plan が止まる）"
  type        = bool
  default     = false
}

variable "kong_grafana_secret_name" {
  description = "kong-grafana の client_secret を持つ K8s Secret の名前。kong_grafana_client_secret_enabled = true にする環境（現状 staging のみ）では、modules/kubernetes/kong-oidc-grafana の secret_name output を渡すこと（default 任せにすると、片方だけ変えたときの食い違いに plan/apply が気づかず、ExternalSecret の Ready を待つ依存も付かない）。kong-grafana を使わない環境（aws/test, gcp/test）はこの default のまま渡さなくてよい"
  type        = string
  default     = "keycloak-config-cli-kong-grafana-secret"
}

variable "kong_grafana_secret_key" {
  description = "kong_grafana_secret_name の Secret 内のキー名。kong_grafana_client_secret_enabled = true にする環境では modules/kubernetes/kong-oidc-grafana の secret_key output を渡すこと"
  type        = string
  default     = "client-secret"
}

variable "grafana_external_url" {
  description = "kong-grafana Client の Redirect URI / Web origins に使う Grafana の外部URL。realm-config/clients/kong-grafana.yaml.tpl が GRAFANA_EXTERNAL_URL を参照しているため、clients に \"kong-grafana\" を選ぶ環境では必須（選ばない環境は不要）。絶対 URL（スキーム + ホスト）でないと apply が止まる（ホスト欠落の \"https://grafana.\" も不可）"
  type        = string
  default     = ""
}

variable "master_frontend_url" {
  description = "master Realm の frontendUrl 上書き値。Admin Console への port-forward 先に合わせる（例: http://localhost:8081）。設定しないと Admin Console の iframe SSO チェックが外部URLを向き、CSP(frame-src 'self') でブロックされる"
  type        = string
}

variable "report_studio_external_url" {
  description = "report-studio の外部公開 URL（スキーム + ホストのみ、末尾スラッシュなし）。realm の Valid Redirect URIs / Post Logout Redirect URIs の起点になる。アプリ側の ALLOWED_ORIGIN と一致していること（ズレると OIDC のコールバックが拒否される）。realm-config/clients/report-studio.yaml.tpl が REPORT_STUDIO_EXTERNAL_URL を参照しているため、clients に \"report-studio\" を選ぶ環境では必須（選ばない環境は不要）。絶対 URL でないと apply が止まる（空だと相対 redirect_uri が realm に登録される）"
  type        = string
  default     = ""
}

variable "realm_name" {
  description = "この環境の realm 名。realm-config/base/<environment>.yaml.tpl の realm フィールドに埋め込む。Keycloak を公開する HTTPRoute のパス限定（/realms/<realm_name>）も同じ値を使うため、環境側の 1 箇所から両方へ配る"
  type        = string

  validation {
    condition     = var.realm_name != ""
    error_message = "realm_name は必須です（realm-config の realm フィールドに埋め込むため空にできません）。"
  }
}

variable "kubecost_external_url" {
  description = "kong-kubecost Client の Redirect URI / Web origins に使う kubecost の外部URL（スキーム + ホストのみ、末尾スラッシュなし）。realm-config/clients/kong-kubecost.yaml.tpl が KUBECOST_EXTERNAL_URL を参照しているため、clients に \"kong-kubecost\" を選ぶ環境では必須（選ばない環境は不要）。Kong の openid-connect プラグインの redirect_uri と完全一致させること。絶対 URL でないと apply が止まる"
  type        = string
  default     = ""
}

variable "kong_kubecost_client_secret_enabled" {
  description = "true にすると kong-kubecost Client の secret を ESO 経由（ExternalSecret → auth ns の Secret）で Job に渡す。clients に \"kong-kubecost\" を選ぶ環境でだけ true にする（食い違うと plan が止まる）。Vault に secret/<vault_secret_prefix>/kong-oidc-kubecost（client_secret）を先に入れておくこと"
  type        = bool
  default     = false
}

variable "secret_store_name" {
  description = "ClusterSecretStore の名前（terraform/modules/kubernetes/vault の secret_store_name output）。kong_kubecost_client_secret_enabled が true のときだけ使い、そのとき空だと plan が止まる（kong-grafana は専用 SecretStore を使うため対象外）"
  type        = string
  default     = ""
}

variable "secret_store_ready" {
  description = "ESO と vault モジュールが有効で ClusterSecretStore が作られるか。kong_kubecost_client_secret_enabled が true のとき false だと plan が止まる（kong-grafana は modules/kubernetes/kong-oidc-grafana 側の vault_ready を見る）"
  type        = bool
  default     = false
}

variable "pod_labels" {
  description = "Pod に付けるラベル（Kyverno require-labels の team / env）。app はモジュールが付ける。"
  type        = map(string)
  default     = {}
}
