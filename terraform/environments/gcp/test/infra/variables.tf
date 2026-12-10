# ============================================================
# 共通変数
# ============================================================

variable "project_id" {
  description = "GCP プロジェクト ID。GCP は project が環境境界のため環境ごとの terraform.tfvars で指定する（CI 変数にすると環境を切り替えても追随しない）。"
  type        = string

  validation {
    condition     = can(regex("^[a-z][a-z0-9-]{4,28}[a-z0-9]$", var.project_id))
    error_message = "project_id は GCP のプロジェクト ID 形式（英小文字始まり、英小文字・数字・ハイフンで 6〜30 文字、末尾はハイフン不可）で指定してください。"
  }
}

variable "region" {
  description = "GCP リージョン（例: asia-northeast1）"
  type        = string
}

variable "base_domain" {
  description = "Kong 公開 URL のベースドメイン。Cloud DNS の権威ゾーンを作り、契約①の platform.dns.base_domain として kubernetes 層へ渡す。ワイルドカード A レコード（*.base_domain → Kong の L4 LB）は LB のアドレスに依存するため kubernetes 層が作る。環境ごとに一意な値にすること（使い回すと NS 委任が競合する）。test は TLS を入れないため公開は http。変更は dns_name の作り直し（ForceNew）になるが、ゾーンには prevent_destroy が掛かっているため、値を直す前に dns.tf の lifecycle ブロックを外すコミットが要る。"
  type        = string

  # 空文字だとアプリ URL が http://keycloak. のように壊れ、Kyverno の HTTPRoute
  # ガードレールも 1 本も生成されないまま公開口だけが開く。fail-fast させる。
  validation {
    condition     = var.base_domain != ""
    error_message = "base_domain は必須です（ホストベースの公開 URL に使用。空文字は非対応）。"
  }

  # 空でないことだけでは " " のような値が通り、ゾーン名やホスト名として壊れた状態で
  # apply まで進む（隔離 root module で実測）。ホスト名の形まで見る。
  # 末尾ドットは付けない（Cloud DNS / Route53 へ渡すときに実装側で付ける）。
  # ラベルは 63 文字以内、最上位ラベルは英字始まり（DNS の上限。"9.9" のような
  # 全数字の TLD はゾーンとして作れないが、形だけ見ると通ってしまう）。
  validation {
    condition     = can(regex("^[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?(\\.[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?)*\\.[a-z]([a-z0-9-]{0,61}[a-z0-9])?$", var.base_domain))
    error_message = "base_domain は小文字のホスト名で指定してください（ラベルを . で 2 つ以上連結。各ラベルは 63 文字以内で最上位ラベルは英字始まり。大文字・空白・末尾ドットは不可）。"
  }

  # 上の regex はラベル単位の上限しか見ない。全体長は別に見る（超えると API エラーまで進む）。
  validation {
    condition     = length(var.base_domain) <= 253
    error_message = "base_domain は 253 文字以内にしてください（DNS 名全体の上限）。"
  }
}

# ============================================================
# Network モジュール変数
# ============================================================

variable "network" {
  description = "VPC ネットワーク設定"
  type = object({
    private_subnet_cidr = string
    data_subnet_cidr    = string
    gke_pods_cidr       = string
    gke_services_cidr   = string
  })

  validation {
    condition     = can(cidrhost(var.network.private_subnet_cidr, 0))
    error_message = "network.private_subnet_cidr は有効な CIDR 形式で指定してください。"
  }

  validation {
    condition     = can(cidrhost(var.network.data_subnet_cidr, 0))
    error_message = "network.data_subnet_cidr は有効な CIDR 形式で指定してください。"
  }

  validation {
    condition     = can(cidrhost(var.network.gke_pods_cidr, 0))
    error_message = "network.gke_pods_cidr は有効な CIDR 形式で指定してください。"
  }

  validation {
    condition     = can(cidrhost(var.network.gke_services_cidr, 0))
    error_message = "network.gke_services_cidr は有効な CIDR 形式で指定してください。"
  }

}

# ============================================================
# Storage モジュール変数
# ============================================================

variable "storage" {
  description = "GCS バケット設定"
  type = object({
    analytics_metering_lifecycle_days = number
    enable_velero_bucket              = optional(bool, true)
    # 既定値を置かない。TTL + 2 日は tfvars を単一ソースにする（未指定なら modules/gcp/storage
    # の validation で落ちる）。
    velero_backup_retention_days = optional(number)
  })
}

# ============================================================
# KMS モジュール変数
# ============================================================

variable "kms" {
  description = "Cloud KMS 設定。Test 環境で作る鍵は Vault の auto-unseal 用 1 本のみ。"
  type = object({
    rotation_period            = optional(string, "7776000s")
    destroy_scheduled_duration = optional(string, "86400s")
  })
  default = {}
}

# ============================================================
# Network 追加変数
# ============================================================

variable "flow_log" {
  description = "VPC フローログ用 Cloud Logging バケット（flow-logs.tf）。保持期間は全環境 90 日以上の方針。"
  type = object({
    retention_days = number
  })

  validation {
    condition     = var.flow_log.retention_days >= 90
    error_message = "flow_log.retention_days は 90 日以上にしてください（全環境 90 日以上の方針）。"
  }
}

variable "kong_access_log_retention_days" {
  description = "Kong のアクセスログの Cloud Logging バケット（kong-access-logs.tf）の保持日数。全環境 90 日以上の方針。"
  type        = number

  validation {
    condition     = var.kong_access_log_retention_days >= 90
    error_message = "kong_access_log_retention_days は 90 日以上にしてください（全環境 90 日以上の方針）。"
  }
}

variable "iap_members" {
  description = "IAP TCP フォワーディング経由で踏み台 VM への SSH を許可するメンバーリスト。踏み台は Cloud SQL への唯一の接続経路でもあるため、個人の user: 列挙ではなく group: で持つこと。例: [\"group:devops@example.com\", \"user:alice@example.com\"]"
  type        = list(string)
}

# ============================================================
# Kubernetes Cluster モジュール変数
# ============================================================

variable "kubernetes_cluster" {
  description = "GKE クラスター設定"
  type = object({
    kubernetes_version    = string
    system_node_count     = optional(number, 1)
    system_machine_type   = optional(string, "e2-standard-4")
    system_node_locations = optional(list(string))
    deletion_protection   = optional(bool, false)
    enable_private_nodes  = optional(bool, false)
    # /28 のみ有効。enable_private_nodes = true の場合は必須（ForceNew）。
    master_ipv4_cidr_block = optional(string)
    # 既定は安全側の false。true にすると許可リストに加えて GCE の公開 IP からの
    # アクセスも許可されるため、有効化するときは意図して明示すること。
    gcp_public_cidrs_access_enabled = optional(bool, false)
    # GKE 組み込みの VPA。k8s 層の vpa chart（helm_charts.vpa）の前提（CRD）になる。
    enable_vertical_pod_autoscaling = optional(bool, false)
  })

  # system_node_count は per-zone のため、複数ゾーンを指定すると実台数が倍化する。
  validation {
    condition = (
      var.kubernetes_cluster.system_node_locations == null ||
      length(var.kubernetes_cluster.system_node_locations) == 1
    )
    error_message = "system_node_locations は 1 ゾーンのみ指定してください（複数ゾーンを列挙すると system_node_count が per-zone セマンティクスに戻り、standalone の Vault の zonal PD とノードのゾーンが一致しなくなります）。raft 3 台などゾーンごとに 1 台ずつ置きたい場合は、リストを指定せず null にしてください（全ゾーンに system_node_count 台ずつ展開され、PD とノードのゾーンが一致します）。"
  }

  # 一度設定すると unset しても戻らないため、別リージョンのゾーン名やリージョン名の誤記は plan で止める。
  validation {
    condition = var.kubernetes_cluster.system_node_locations == null || alltrue([
      for z in var.kubernetes_cluster.system_node_locations : can(regex("^${var.region}-[a-z]$", z))
    ])
    error_message = "system_node_locations には region（${var.region}）配下のゾーン名を指定してください（例: asia-northeast1-b）。"
  }

  # null のまま enable_private_nodes = true にすると、firewall の source_ranges が [null] になり
  # plan は通って apply で落ちる。
  validation {
    condition = (
      !var.kubernetes_cluster.enable_private_nodes ||
      var.kubernetes_cluster.master_ipv4_cidr_block != null
    )
    error_message = "enable_private_nodes = true のときは master_ipv4_cidr_block（/28）が必須です。"
  }

  # 逆方向。false のときは private_cluster_config ブロックごと作られないため、
  # 値を書いても無言で捨てられる。
  validation {
    condition = (
      var.kubernetes_cluster.enable_private_nodes ||
      var.kubernetes_cluster.master_ipv4_cidr_block == null
    )
    error_message = "enable_private_nodes = false のときは master_ipv4_cidr_block を指定しないでください（無言で捨てられます）。"
  }

  # /28 以外やホストビットの立った指定は plan では通り GKE API が apply で弾く。
  validation {
    condition = var.kubernetes_cluster.master_ipv4_cidr_block == null || try(
      var.kubernetes_cluster.master_ipv4_cidr_block == "${cidrhost(var.kubernetes_cluster.master_ipv4_cidr_block, 0)}/28",
    false)
    error_message = "master_ipv4_cidr_block は /28 かつホストビットを立てずに指定してください（例: 172.16.0.0/28）。"
  }
}

# ============================================================
# コントロールプレーン到達制御
# ============================================================

variable "master_authorized_networks" {
  description = "GKE コントロールプレーンへのアクセスを許可する CIDR リスト（社内 IP 等）。Cloud NAT の出口 IP は main.tf で module.network.nat_external_ip から自動的に追加するため、ここには含めないこと。0 件は全許可と同義になるため 1 件以上を必須とする。"
  type = list(object({
    cidr_block   = string
    display_name = string
  }))

  validation {
    condition     = length(var.master_authorized_networks) > 0
    error_message = "master_authorized_networks は 1 つ以上指定してください（空にすると全許可に戻ります）。"
  }

  validation {
    condition     = alltrue([for n in var.master_authorized_networks : can(cidrhost(n.cidr_block, 0))])
    error_message = "master_authorized_networks の cidr_block は有効な CIDR 形式で指定してください。"
  }

  # cidrhost() はホストビットの立った指定（203.0.113.10/24）も通すが GKE API は apply で弾く。
  # /32 を /24 と打ち間違えるとロックアウトに直結するため正規化一致まで見る。
  validation {
    condition = alltrue([
      for n in var.master_authorized_networks :
      try(n.cidr_block == "${cidrhost(n.cidr_block, 0)}/${split("/", n.cidr_block)[1]}", false)
    ])
    error_message = "master_authorized_networks の cidr_block はホストビットを立てずに指定してください（例: 203.0.113.10/32）。"
  }
}

variable "node_groups" {
  description = "GKE App Node Pool の設定マップ。台数制御は per-zone（min_node_count / max_node_count）と total（total_min_node_count / total_max_node_count / location_policy）のいずれか一方を使う（排他）。どちらも未指定の場合は node_count で固定台数（per-zone）。この場合 node_count は必須（validation で強制）。node_role は node-role ラベルの値になる。Helm chart の nodeSelector / nodeAffinity と一致させること（共通 values で node-role: app が既定）。labels（node-role と共通ラベル以外の追加ラベル）と taints（{key, value, effect}）は専用プール用で、既定は空（付かない）。検証はモジュール側が行う。"
  type = map(object({
    machine_type         = string
    node_count           = optional(number)
    min_node_count       = optional(number)
    max_node_count       = optional(number)
    total_min_node_count = optional(number)
    total_max_node_count = optional(number)
    location_policy      = optional(string)
    disk_size_gb         = optional(number, 100)
    disk_type            = optional(string, "pd-standard")
    spot                 = optional(bool, false)
    node_role            = optional(string, "app")
    labels               = optional(map(string), {})
    taints = optional(list(object({
      key    = string
      value  = string
      effect = string
    })), [])
  }))

  validation {
    condition     = length(var.node_groups) > 0
    error_message = "node_groups は 1 つ以上定義してください。"
  }

  # per-zone（min/max_node_count）と total（total_min/max_node_count）は排他。
  validation {
    condition = alltrue([
      for np in values(var.node_groups) :
      (
        (np.min_node_count != null && np.max_node_count != null && np.total_min_node_count == null && np.total_max_node_count == null) ||
        (np.total_min_node_count != null && np.total_max_node_count != null && np.min_node_count == null && np.max_node_count == null) ||
        (np.min_node_count == null && np.max_node_count == null && np.total_min_node_count == null && np.total_max_node_count == null)
      )
    ])
    error_message = "per-zone（min_node_count / max_node_count）と total（total_min_node_count / total_max_node_count）は排他です。どちらか一方のみ指定するか、両方省略して node_count を使ってください。"
  }

  # location_policy は autoscaling block の中でしか使われないため、
  # 静的モードで指定しても無言で捨てられる。値の妥当性と併せて弾く。
  validation {
    condition = alltrue([
      for np in values(var.node_groups) :
      np.location_policy == null || (
        contains(["ANY", "BALANCED"], np.location_policy) &&
        (np.min_node_count != null || np.total_min_node_count != null)
      )
    ])
    error_message = "location_policy は \"ANY\" または \"BALANCED\" のみ指定でき、オートスケール（per-zone / total）有効時にのみ指定できます。"
  }

  # 静的モードで node_count を省略すると GKE 側のデフォルト台数に依存する。
  validation {
    condition = alltrue([
      for np in values(var.node_groups) :
      (np.min_node_count != null || np.total_min_node_count != null) || np.node_count != null
    ])
    error_message = "オートスケール（per-zone / total）を指定しない場合は node_count を明示してください。"
  }

  # autoscaling 有効時の node_count は main.tf で null に潰されるため書いても効かない。
  # per-zone から total へ移行する際の消し忘れを plan で止める。
  validation {
    condition = alltrue([
      for np in values(var.node_groups) :
      (np.min_node_count == null && np.total_min_node_count == null) || np.node_count == null
    ])
    error_message = "オートスケール（per-zone / total）を指定する場合は node_count を指定しないでください（指定しても無視されます）。"
  }

  # 大小関係は plan では通り apply 時に GKE API エラーになるため、ここで弾く。
  validation {
    condition = alltrue([
      for np in values(var.node_groups) :
      (np.min_node_count == null || np.max_node_count == null || np.min_node_count <= np.max_node_count) &&
      (np.total_min_node_count == null || np.total_max_node_count == null || np.total_min_node_count <= np.total_max_node_count)
    ])
    error_message = "min_node_count <= max_node_count、total_min_node_count <= total_max_node_count である必要があります。"
  }

  validation {
    condition = alltrue([
      for np in values(var.node_groups) :
      can(regex("^[a-z0-9]([-a-z0-9]*[a-z0-9])?$", np.node_role))
    ])
    error_message = "node_role は Kubernetes ラベル値として有効な文字列（英小文字・数字・ハイフン、先頭と末尾は英小文字または数字）で指定してください。"
  }
}

variable "workload_identities" {
  description = "GKE Workload Identity の設定マップ。各アプリの KSA と GSA を紐付ける。"
  type = map(object({
    namespace       = string
    service_account = string
    roles           = optional(list(string), [])
  }))
  default = {}
}

# ============================================================
# Database モジュール変数
# ============================================================

variable "database_master_password_versions" {
  description = "Cloud SQL 管理者パスワードのバージョン番号マップ（インスタンスキー → バージョン番号）。インクリメントするとパスワードがローテーションされ Secret Manager の値も同時に更新される。未指定インスタンスはバージョン 1 が使われる。CI 変数や tfvars への注入は不要（ephemeral で自動生成される）。"
  type        = map(number)
  default     = {}

  validation {
    condition     = alltrue([for k in keys(var.database_master_password_versions) : contains(keys(var.database.instances), k)])
    error_message = "database_master_password_versions のキーは database.instances のキーセット内でなければなりません。"
  }

  validation {
    # キーを消すとバージョンが 1 に戻り、意図しないローテーションが走る。
    # 一度でも指定したら全インスタンス分を明示させる（空マップ = 全インスタンス版数 1 は許容）。
    condition = length(var.database_master_password_versions) == 0 || alltrue([
      for k in keys(var.database.instances) : contains(keys(var.database_master_password_versions), k)
    ])
    error_message = "database_master_password_versions を指定する場合は database.instances の全キーを列挙してください（キーを消すとバージョンが 1 に戻り意図しないローテーションが発生します）。"
  }
}

variable "database" {
  description = "Cloud SQL インスタンス設定"
  type = object({
    # 自動バックアップの開始時刻（UTC、HH:MM）。未指定はモジュールの既定（19:00）。
    backup_start_time = optional(string)
    # メンテナンスウィンドウの曜日（1=月〜7=日）と開始時刻（UTC）。未指定はモジュールの既定。
    maintenance_window_day  = optional(number)
    maintenance_window_hour = optional(number)
    instances = map(object({
      tier              = string
      disk_size         = number
      disk_type         = string
      availability_type = string
    }))
  })

  validation {
    condition     = contains(keys(var.database.instances), "app-db") && contains(keys(var.database.instances), "analytics-catalog-db")
    error_message = "database.instances マップには 'app-db' と 'analytics-catalog-db' キーが必要です。"
  }
}

# ============================================================
# GitLab Runner モジュール変数
# ============================================================

variable "gitlab_runner" {
  description = "GitLab Runner GCE VM 設定"
  type = object({
    machine_type          = string
    zone                  = string
    gitlab_runner_version = string
    concurrent_jobs       = number
    # 未指定ならモジュールが name_prefix から導出する。任意名を付けたいときだけ書く。
    runner_token_secret_id = optional(string, "")
    # 同じ VM に相乗りさせる別プロジェクトの Runner（R-4.5 の移設先など）。
    # token_store は Secret Manager の Secret ID、gitlab_project_id は GitLab の数値 ID。
    # 構築スクリプト（setup-gcp-test.sh）が terraform console でこの値を読み、token_store ごとに
    # Runner を GitLab API で作って格納する。module には token_store を同じ並びのまま渡す
    # （map にしないのは keys() が辞書順に並べ替えるため。並びは startup-script の登録順になる）。
    extra_runners = optional(list(object({
      token_store       = string
      gitlab_project_id = number
    })), [])
  })

  validation {
    condition = alltrue([
      for r in var.gitlab_runner.extra_runners :
      r.gitlab_project_id > 0 && r.gitlab_project_id == floor(r.gitlab_project_id)
    ])
    error_message = "gitlab_runner.extra_runners の gitlab_project_id は正の整数（GitLab の数値 ID）にしてください。パスは使えません。"
  }

  validation {
    condition     = alltrue([for r in var.gitlab_runner.extra_runners : trimspace(r.token_store) != ""])
    error_message = "gitlab_runner.extra_runners の token_store は空にできません。"
  }

  validation {
    condition     = length(distinct([for r in var.gitlab_runner.extra_runners : r.token_store])) == length(var.gitlab_runner.extra_runners)
    error_message = "gitlab_runner.extra_runners の token_store が重複しています。1 つの置き場に 2 本の Runner の token は入りません。"
  }

  # 検査と「古い Runner」の一覧はプロジェクト単位で、同じプロジェクトに 2 本あると区別できない。
  validation {
    condition     = length(distinct([for r in var.gitlab_runner.extra_runners : r.gitlab_project_id])) == length(var.gitlab_runner.extra_runners)
    error_message = "gitlab_runner.extra_runners の gitlab_project_id が重複しています。1 つの環境に同じプロジェクトの Runner は 1 本までです。"
  }
}

# ============================================================
# 夜間停止（Runner VM・踏み台 VM）
# ============================================================

variable "instance_schedule" {
  description = "Runner VM と踏み台 VM を止める・起こす時刻（cron）。null なら止めない。"
  type = object({
    start     = string
    stop      = string
    time_zone = string
  })
  default = null
}

# ============================================================
# ScalarDB Analytics
# ============================================================

variable "scalardb_analytics_enabled" {
  description = "ScalarDB Analytics Server 用の内部 LoadBalancer の IP を予約するかどうか。kubernetes 層の helm_charts.scalardb_analytics.enabled を true にするなら、こちらも true にして先に apply すること（infra が kubernetes 層の宣言を読まないため二重管理になる。kubernetes 層の整合ガードが、infra が false のまま kubernetes 側だけ true にされたことを plan で止める。infra だけ true は有効化の途中の状態として許す）。true にするには workload_identities.scalardb_analytics（メータリング用 GSA）も要る（予約 IP の precondition が止める）。"
  type        = bool
  default     = false
}

# ============================================================
# Dataproc モジュール変数
# ============================================================

variable "dataproc" {
  description = "Dataproc クラスター設定"
  type = object({
    enabled                           = optional(bool, true)
    idle_delete_ttl                   = optional(string, "3600s")
    master_machine_type               = optional(string, "n2-standard-4")
    worker_machine_type               = optional(string, "n2-standard-4")
    worker_count                      = optional(number, 2)
    preemptible_worker_count          = optional(number, 2)
    image_version                     = optional(string, "2.2-debian12")
    log_expiration_days               = optional(number, 30)
    analytics_spark_connector_version = optional(string, "")
  })
  default = {}
}

# ============================================================
# 監査ログのログベースアラート（audit-log-alerts.tf）
# ============================================================

variable "audit_log_alerts" {
  description = <<-EOT
    監査ログのログベースアラート 6 本（L-1〜L-5 と通知の送信失敗 N-1）と Slack の通知チャネル。

    enabled: false の間は Slack トークンを入れる Secret の入れ物・その読み取りの付与と monitoring API の有効化だけを作る
    （monitoring.* の権限は使わない）。true の apply は Secret の版（slack_token_secret_version）を読むので、
    版が無いと落ちる。版は README「監査ログのアラートの初回の手順」の
    `setup-gcp-test.sh bootstrap-alert-token` で登録する（false に戻すと通知チャネルとポリシーが destroy される）。
    failure_email: 通知の送信失敗を知らせるメール（Slack が壊れたときに気づくため。プロジェクト内のすべての
    通知チャネルの失敗が対象。空なら作らない。group は外部の送信元を受け付けないと届かないので使えない場合がある。
    modules/gcp/audit-log-alerts の failure_email を参照）。
    slack_token_secret_version: Secret Manager の版の番号。トークンを差し替えたら上げる
    （上げないと通知チャネルに反映されず、通知が黙って止まる）。
  EOT
  type = object({
    enabled                    = bool
    slack_channel_name         = string
    slack_token_secret_version = number
    failure_email              = string
  })
}

variable "audit_log_alerts_read_token" {
  description = "Slack のトークンを Secret Manager から読むか。MR の plan（全ブランチから使える plan 用 SA）は false を渡して読ませない（.gitlab-ci.yml の terraform_gcp_infra_plan のジョブの variables:）。main の plan（plan(refresh) SA）は同じジョブの rules: の variables: で true に上書きし、apply・手元は既定の true（setup-gcp-test.sh の apply-infra が plan SA で取る保存しない確認用の plan だけは false を渡す）。false の plan は、トークンの読み取りが通ることを確かめない。tfvars には書かない（tfvars は環境変数より優先される。apply のジョブは、環境変数・TF_CLI_ARGS / TF_CLI_ARGS_apply・root の tfvars にこの変数があれば止める）。"
  type        = bool
  default     = true
}
