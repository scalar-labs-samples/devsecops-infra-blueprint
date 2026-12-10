variable "enabled" {
  description = "ScalarDB Analytics Server のインストールを有効にするか"
  type        = bool
}

variable "chart_version" {
  description = "ScalarDB Analytics Server Helm chart のバージョン"
  type        = string
}

variable "environment" {
  description = "環境名 (e.g. test, staging)"
  type        = string
}

variable "service_account_annotations" {
  description = "Analytics Server ServiceAccount に付与するアノテーション。AWS IRSA の場合は eks.amazonaws.com/role-arn を指定。クラウド非依存のため map(string) で受け取る。"
  type        = map(string)
  default     = {}
}

variable "rds_ca_bundle_url" {
  description = "RDS CA証明書バンドルの取得URL（呼び出し元で組み立てて渡す）。AWS RDS を使う場合は必須。Azure PostgreSQL など CA バンドル取得が不要なクラウドでは null を指定する。"
  type        = string
  default     = null
}

variable "env_values_is_template" {
  description = "環境別 values ファイル（values-{environment}.yaml、または env_values_override.path）を templatefile() で展開するか。接続先を直書きしたファイルでは false にすること。true の場合はファイル側で ANALYTICS_DB_ENDPOINT / ANALYTICS_DB_PORT を使い、$${env:...} をエスケープしておく必要がある。"
  type        = bool
  default     = false
}

variable "analytics_catalog_db_address" {
  description = "analytics-catalog-db の RDS ホスト名（ポートなし）"
  type        = string
}

variable "analytics_catalog_db_port" {
  description = "analytics-catalog-db の RDS ポート番号"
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

variable "analytics_server_service_host" {
  description = "analytics-cli が Analytics Server に接続するための K8s サービスホスト名（FQDN）"
  type        = string
  # Helm の fullname テンプレートはリリース名にチャート名が含まれる場合は重複しない。
  # リリース名 "scalardb-analytics-server" にチャート名 "scalardb-analytics-server" が含まれるため
  # サービス名は "scalardb-analytics-server"（重複なし）になる。
  default = "scalardb-analytics-server.scalardb-analytics.svc.cluster.local"
}

variable "vpc_cidr" {
  description = "VPC CIDR。クラスタの外（EMR・Dataproc など）から external_service 経由で届く通信を NetworkPolicy で許可する範囲。"
  type        = string
}

variable "extra_values_files" {
  description = "追加の環境固有 Helm values ファイルパスのリスト。基本値の上に重ねて適用される。templatefile() は掛からない（file() で読む）ため $${...} は展開されない。properties のような文字列は丸ごと置き換わるので、部分上書きしたいなら env_values_override で環境別ファイルごと差し替えること。"
  type        = list(string)
  default     = []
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
  description = "secret_store_name が指す ClusterSecretStore が実際に解決可能か。ESO と vault モジュールの両方が有効な場合のみ true にすること。false のまま設定すると ExternalSecret が secret_store_name を解決できず ScalarDB Analytics Server が起動失敗する。"
  type        = bool
}

variable "metering_remote_secret_key" {
  description = "metering 認証情報を Vault ではなくクラウドのシークレットストアから読む場合の remoteRef.key。クラウド固有の命名（AWS なら Secrets Manager のシークレット名。呼び出し元は infra 層の output をそのまま渡すこと）。null（既定）ならこのモジュールは従来どおり Vault の {vault_secret_prefix}/scalardb-analytics-metering を読む。"
  type        = string
  default     = null

  # 空文字は「cloud store を使う」と判定されたうえで remoteRef.key が空の ExternalSecret になる。
  # apply は通り、ESO だけが実行時に失敗するため plan では気づけない。
  validation {
    condition     = var.metering_remote_secret_key == null || trimspace(var.metering_remote_secret_key) != ""
    error_message = "metering_remote_secret_key に空文字は渡せません。Vault を使う場合は null を渡してください。"
  }
}

variable "cloud_secret_store_name" {
  description = "metering_remote_secret_key が指すシークレットを読む ClusterSecretStore の名前。ExternalSecret の data[].sourceRef.storeRef から参照される。metering_remote_secret_key が null のときは使われない。"
  type        = string
  default     = "cloud-secrets"

  validation {
    condition     = can(regex("^[a-z0-9]([-a-z0-9]*[a-z0-9])?$", var.cloud_secret_store_name))
    error_message = "cloud_secret_store_name は RFC1123 準拠の名前（小文字英数字とハイフン）である必要があります。"
  }
}

variable "cloud_secret_store_ready" {
  description = "cloud_secret_store_name が指す ClusterSecretStore が実際に解決可能か。ESO と ESO 用 IRSA ロールの両方が有効な場合のみ true にすること。metering_remote_secret_key を渡す場合は true である必要がある。false のまま設定すると ExternalSecret の metering 2キーが解決できず ScalarDB Analytics Server が起動失敗する。"
  type        = bool
  default     = false
}

# ============================================================
# クラウドごとの差し替え口。どの既定値も「今の AWS の挙動」と同じにして、
# 既存の呼び出し（AWS test / staging、Azure test）の plan に差分を出さない。
# ============================================================

variable "env_values_override" {
  description = "環境別 values ファイル（既定は values-{environment}.yaml）を別のファイルに差し替える。null なら従来どおり。path のファイルにも env_values_is_template = true なら templatefile() が掛かり、template_vars は既定の ANALYTICS_DB_ENDPOINT / ANALYTICS_DB_PORT に足して渡す。helm の values は properties のような文字列を丸ごと置き換えるため、extra_values_files で上書きできない値を環境別ファイルごと入れ替えるときに使う。"
  type = object({
    path          = string
    template_vars = optional(map(string), {})
  })
  default = null

  validation {
    condition     = var.env_values_override == null ? true : fileexists(var.env_values_override.path)
    error_message = "env_values_override.path のファイルが存在しません。"
  }

  validation {
    condition     = var.env_values_override == null ? true : length(setintersection(keys(var.env_values_override.template_vars), ["ANALYTICS_DB_ENDPOINT", "ANALYTICS_DB_PORT"])) == 0
    error_message = "env_values_override.template_vars に ANALYTICS_DB_ENDPOINT / ANALYTICS_DB_PORT は渡せません。カタログ DB の接続先は analytics_catalog_db_address / analytics_catalog_db_port だけを出所にします（黙って上書きも無視もしないため plan で止めます）。"
  }

  # false のまま差し替えると file() で読まれ、${...} がリテラルのまま Helm に流れて Pod の起動失敗になる。
  validation {
    condition     = var.env_values_override == null ? true : var.env_values_is_template
    error_message = "env_values_override を渡すときは env_values_is_template = true にしてください（false だと template_vars が展開されず、$${...} がリテラルのまま Helm に渡ります）。"
  }
}

variable "external_service" {
  description = "クラスタの外（EMR・Dataproc など）から Analytics Server に届くための Service の形。既定は NodePort（31051 / 31052）。type = \"LoadBalancer\" では load_balancer_ip を必須とし、ports の node_port は自動採番に任せる。chart の Service は ClusterIP のまま変えない（この Service はモジュールが別に作る）。"
  type = object({
    type                        = optional(string, "NodePort")
    load_balancer_ip            = optional(string)
    load_balancer_source_ranges = optional(list(string), [])
    external_traffic_policy     = optional(string)
    annotations                 = optional(map(string), {})
  })
  default = {}

  validation {
    condition     = contains(["NodePort", "LoadBalancer"], var.external_service.type)
    error_message = "external_service.type は NodePort か LoadBalancer のどちらかです。"
  }

  validation {
    condition     = var.external_service.external_traffic_policy == null ? true : contains(["Cluster", "Local"], var.external_service.external_traffic_policy)
    error_message = "external_service.external_traffic_policy は null か Cluster / Local のどれかです。"
  }
}

variable "secret_keys" {
  description = "Secret（scalardb-analytics-server-secret）に載せるキーの集合。license = ライセンス、catalog_db = カタログ DB の認証情報、app_db = ScalarDB（app-db）の所有者ロール、metering = メータリングの Access Key。ExternalSecret の data をこの集合で組み立てる。既定は全部（今の挙動）。Workload Identity でメータリングを書く環境は metering を外す（Vault にキーが無く、読む設定のままだと同期に失敗して Pod が起動しない）。"
  type        = set(string)
  default     = ["license", "catalog_db", "app_db", "metering"]

  validation {
    condition     = length(setsubtract(var.secret_keys, ["license", "catalog_db", "app_db", "metering"])) == 0
    error_message = "secret_keys に使えるのは license / catalog_db / app_db / metering だけです。"
  }

  # license と catalog_db が無いとサーバーは起動しない。
  validation {
    condition     = contains(var.secret_keys, "license") && contains(var.secret_keys, "catalog_db")
    error_message = "secret_keys には license と catalog_db が必須です。"
  }

  # metering を外したのに別ストアの読み先を渡すと、渡した値が黙って無視される。
  validation {
    condition     = contains(var.secret_keys, "metering") || var.metering_remote_secret_key == null
    error_message = "secret_keys から metering を外した場合、metering_remote_secret_key は null にしてください（渡しても使われません）。"
  }
}

variable "metadata_server_egress" {
  description = "メタデータサーバーへの egress（NetworkPolicy allow-analytics-egress に足す規則）。Workload Identity のトークン取得先で、GKE Dataplane V2 ではこの宛先の許可が要る。null なら足さない（IRSA は STS へ 443 で出るので AWS は不要）。"
  type = object({
    cidr = string
    port = number
  })
  default = null

  validation {
    condition     = var.metadata_server_egress == null ? true : can(regex("^[0-9]{1,3}(\\.[0-9]{1,3}){3}/32$", var.metadata_server_egress.cidr))
    error_message = "metadata_server_egress.cidr は IPv4 の単一アドレス（/32）にしてください。範囲を広げると egress の許可が意図より広がります。"
  }

  validation {
    condition     = var.metadata_server_egress == null ? true : (var.metadata_server_egress.port >= 1 && var.metadata_server_egress.port <= 65535)
    error_message = "metadata_server_egress.port は 1〜65535 です。"
  }
}

variable "pod_labels" {
  description = "Pod に付けるラベル（Kyverno require-labels の team / env）。app はモジュールが付ける。"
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
