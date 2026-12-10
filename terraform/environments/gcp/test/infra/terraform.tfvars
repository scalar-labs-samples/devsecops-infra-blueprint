project_id = "my-infra-test"
region     = "asia-northeast1"

# Kong 公開 URL のベースドメイン。親ゾーン example.com（AWS Route53）への NS 委任は
# apply 後に手動で行う（README「人手の作業」）。
# 環境ごとに一意にすること。AWS test は test.example.com を使っている。
# test は TLS を入れないため公開は http（AWS test と同じ）。
base_domain = "gcp-test.example.com"

# 踏み台 VM への SSH 許可リスト。踏み台は専用 SA（roles/container.developer のみ）で動くため、
# 実質「クラスター内の全 namespace の Kubernetes オブジェクトを読み書きできる人」のリスト。
# container.developer は Secret の読み取りも含むので、DB 認証情報・registry 認証情報も
# 読める（modules/gcp/network の google_project_iam_member.bastion_container_developer の注記）。
# Cloud SQL は ipv4_enabled = false のため、障害時に管理者パスワードで直接接続する経路も
# 踏み台が唯一の入口になる。個人を列挙すると
# その 1 名が単一障害点になり、退職・異動のたびに tfvars を編集して apply する必要も出るため
# group で持つ。メンバーの増減は Google Workspace 側で行い、Terraform の差分にはしない。
iap_members = ["group:infra-operators@example.com"]

network = {
  private_subnet_cidr = "10.0.0.0/20"
  data_subnet_cidr    = "10.0.16.0/24"
  gke_pods_cidr       = "10.1.0.0/16"
  gke_services_cidr   = "10.2.0.0/20"
}

flow_log = {
  retention_days = 90
}

# Kong のアクセスログ（kong-access-logs.tf）。Alloy が伏せた後の行を 90 日残す
kong_access_log_retention_days = 90

storage = {
  analytics_metering_lifecycle_days = 90   # AWS 版に合わせた値
  enable_velero_bucket              = true # AWS / Azure test 環境と同様に有効化
  # ⚠️ TTL を変更する場合は kubernetes/terraform.tfvars の velero.ttl も必ず合わせて変更すること
  # GCS 削除 = Velero TTL + 2日バッファ（現在: TTL 7日 → 9日。AWS test と同じ）
  velero_backup_retention_days = 9
}

kubernetes_cluster = {
  # 下限値。作成時の 1.35.6 が REGULAR に無かったため、GKE が STABLE チャンネルに登録した
  # （チャンネルはモジュールの release_channel = STABLE で明示している）。
  # パッチ版は平日夜のウィンドウで自動、マイナー版は除外（block_minor_upgrades）で止めて人が上げる。
  # apply 前に `gcloud container get-server-config --region asia-northeast1 --format="yaml(channels)"` で要確認。
  kubernetes_version = "1.35"
  # system ノードは total 1 台（node_locations で 1 ゾーン固定 + node_count = 1）。
  # AWS test の system_node_az + desired_size = 1 と同じセマンティクス。
  # ただし AWS の max_size = 2（ノード障害時のスケールアウト用）に相当する設定は無い。
  system_node_count = 1
  # e2-standard-4: 4 vCPU / 16 GB。AWS t3.xlarge 相当。
  # 台数を 3 → 1 台に削減したため、1 ノードあたりの容量を引き上げる（台数削減とリサイズはセット）。
  system_machine_type = "e2-standard-4"
  # Vault の zonal PD とノードのゾーンを一致させるための固定。
  # 一度設定したゾーンは unset しても元に戻らない（GCP 公式 Note）。
  # 現時点で PVC 由来の PD は無いためゾーン制約は無く、以降の PV がこのゾーンに固定される。
  system_node_locations = ["asia-northeast1-b"]
  deletion_protection   = false # Test 環境は使い捨て。Staging は true を指定すること。

  # ノードから外部 IP を外し、egress を Cloud NAT に集約する。
  enable_private_nodes = true
  # コントロールプレーンは Google 管理の peered VPC に置かれるため自 VPC のアドレスを
  # 消費しない。既存の 10.0 系グリッド（private/data/pods/services）と重複しない
  # 値として確定（社内ネットワークでの 172.16.0.0/12 未使用を 確認済み）。
  # 変更にはクラスター再作成が伴う（ForceNew）。
  master_ipv4_cidr_block = "172.16.0.0/28"
  # 許可リスト（社内 IP + NAT 出口 IP）に加えて GCE の公開 IP からの到達を許可しない。
  gcp_public_cidrs_access_enabled = false
  # GKE 組み込みの VPA。apply でワークロードが作り直されることがあるので時刻を周知する。
  # k8s 層の helm_charts.vpa.enabled を true にする前に apply しておく（CRD が前提）。
  enable_vertical_pod_autoscaling = true
}

# コントロールプレーンへのアクセスを許可する CIDR（社内 IP のみ）。
# Cloud NAT の出口 IP は main.tf 側で自動的に追加される。
# aws/test の public_access_cidrs と同じ値（環境ごとの社内 WiFi IP 変更時は両方直すこと）。
master_authorized_networks = [
  { cidr_block = "203.0.113.10/32", display_name = "office" },
]

node_groups = {
  app = {
    # e2-standard-8: 8 vCPU / 32 GB。AWS t3.2xlarge 相当。
    # 台数を 3 → 0〜1 台（total 指定）に削減したため、容量を維持するためマシンタイプを引き上げる。
    machine_type = "e2-standard-8"
    # total 指定: AWS ASG desired_size と同じセマンティクス（総台数）。
    # per-zone の min/max_node_count とは排他（同時指定すると validation エラー）。
    total_min_node_count = 0
    total_max_node_count = 1
    # "ANY": Spot VM の空きがあるゾーンを優先し、プリエンプションリスクを低減する（GCP 公式推奨）。
    # ゾーン分散のみで SKU 分散は補えない。GKE は 1 プール 1 machine_type のため、
    # AWS の instance_types 5 種 Spot フォールバックに相当する仕組みは無い。
    location_policy = "ANY"
    disk_size_gb    = 50
    disk_type       = "pd-standard" # Test 環境は SSD 不要
    spot            = true          # Test 環境はコスト削減のため Spot VM を使用
  }
}

workload_identities = {
  scalardb = {
    namespace = "scalardb"
    # KSA 名は modules/kubernetes/scalardb が作成する "scalardb-cluster" と一致させること。
    service_account = "scalardb-cluster"
    # ScalarDB は JDBC（username/password）で Cloud SQL に接続するため GCP ロールは不要。
    # Cloud SQL Auth Proxy サイドカー導入時は roles/cloudsql.client を追加すること。
    roles = []
    # KSA の iam.gke.io/gcp-service-account アノテーションは kubernetes 層 + values-gcp.yaml の
    # serviceAccountName 明示の両方が揃って配線済み。roles は空のため権限はまだ無い。
  }
  vault = {
    namespace       = "vault"
    service_account = "vault"
    # unseal 鍵の使用権限は main.tf の google_kms_crypto_key_iam_member.vault_unseal で
    # 鍵 1 本に絞って付与する。ここでプロジェクト全体スコープのロールを足さないこと。
    roles = []
  }
  # Secret Manager 直結 ClusterSecretStore の前提工事。namespace / service_account は
  # outputs.tf の serviceAccountRef と一致させること（ずれると ESO が PermissionDenied）。
  external_secrets = {
    namespace       = "external-secrets"
    service_account = "external-secrets"
    # ここで足せるのはプロジェクト全体スコープだけで、同居する Cloud SQL 管理者パスワードと
    # Runner トークンまで ESO が読めてしまう。vault と同じく 0 個にし、store を作る回に
    # secret 単位の binding で付ける。
    roles = []
  }
  # バケット権限は modules/gcp/storage が velero バケットにだけ付ける
  velero = {
    namespace       = "velero"
    service_account = "velero"
    roles           = []
  }
  # ScalarDB Analytics Server のメータリング（キーを発行せず Application Default Credentials で書く）。
  # KSA は modules/kubernetes/scalardb-analytics が作る名前と一致させること（scalardb-analytics.tf の precondition が見る）。
  # バケット権限は modules/gcp/storage がメータリングバケットにだけ付ける。
  scalardb_analytics = {
    namespace       = "scalardb-analytics"
    service_account = "scalardb-analytics-server"
    roles           = []
  }
  # Alloy が Kong のアクセスログを Telemetry API（OTLP）経由で Cloud Logging に書く。
  # KSA は monitoring module の helm_release "alloy" から chart が作る名前。
  # 書き込みに要るのは logging.logEntries.create だけ（roles/telemetry.logsWriter も同じ権限 1 つで中身は同じ）。
  # ログの書き込みはバケット単位に絞れないため、プロジェクト全体のロールになる。
  alloy = {
    namespace       = "monitoring"
    service_account = "alloy"
    roles           = ["roles/logging.logWriter"]
  }
}

gitlab_runner = {
  machine_type = "e2-medium" # 2 vCPU / 4 GB。AWS t3.medium 相当。
  zone         = "asia-northeast1-a"
  # ここを変えるのが Runner のバージョン更新。利用可能な版は
  # https://gitlab.com/gitlab-org/gitlab-runner/-/releases
  # 公式は GitLab 本体と major.minor を揃えることを推奨（gitlab.com は継続更新）。
  # 変更後は terraform apply だけでは反映されず VM の停止・起動が必要（startup-script が再実行される）。
  gitlab_runner_version = "19.4.1"
  # runner_token_secret_id は指定しない。モジュールが name_prefix から導出し、
  # 名前は terraform output -raw gitlab_runner_token_secret_id で引ける。
  concurrent_jobs = 4
  # concurrent_jobs は稼働 Runner 数で均等に按分される（modules/gcp/gitlab-runner の
  # runner_limit）。1本追加するごとに my-infrastructure 自身の実効並列も下がる
  # （現在は 4 ÷ 2 = 2）。3本目を足すと 4 ÷ 3 = 1 になる。
  # 按分は startup-script が毎起動 config.toml に書き戻すため、値を変えたら VM の停止・起動が要る。
  # 移設先 別プロジェクトの project runner を同じ VM に相乗りさせる（R-4.5）。
  # token_store は Secret ID、gitlab_project_id は GitLab の数値 ID。
  # setup-gcp-test.sh bootstrap-runner-token がこの一覧から Runner を API で作って Secret に格納する。
  # タグ（self-hosted, gcp/test）は全 Runner 共通で、スクリプトの設定（RUNNER_TAGS）から付く。
  extra_runners = [
    { token_store = "other-project-gcp-test-runner-token", gitlab_project_id = 11111111 }, # other-project
  ]
}

# Runner VM と踏み台 VM の夜間停止。GKE と Cloud SQL は CI の env:stop:gcp / env:start:gcp が
# 止めて起こす。どちらのジョブも Runner VM の上で動くので、時刻は次の順を保つこと。
#   平日 21:00 と 21:30 env:stop:gcp（パイプラインスケジュール） → 22:00 VM 停止
#   平日 8:30 VM 起動 → 9:00 env:start:gcp（パイプラインスケジュール）
# VM の操作は最大 15 分遅れて始まる。22:00〜翌 8:30 と土日は GCP Runner が居ないため、
# GCP 向けの CI ジョブ（plan / apply）はその間動かない。
instance_schedule = {
  start     = "30 8 * * 1-5"
  stop      = "0 22 * * *"
  time_zone = "Asia/Tokyo"
}

# Cloud SQL 管理者パスワードのバージョン。インクリメントするとローテーションが走る。
# キーの削除は validation で禁止（削除すると 1 に戻り意図しないローテーションが発生する）。
# 番号は単調増加のみ。デクリメントも差分になりローテーションが走るため戻さないこと
# （validation は v >= 1 しか見ないので減る方向は素通りする）。
database_master_password_versions = {
  app-db               = 2 # 適用済みの実効値。ローテーションの実測で 1 → 2 に上げたもので、検証用の一時変更ではない
  analytics-catalog-db = 1
}

database = {
  # 自動バックアップは止めているインスタンスでは走らない（公式: "while your instance is running"）。
  # 夜間停止（平日 21:00〜翌 9:00 と土日）の外に置く。03:00 UTC = JST 12:00 から 4 時間の窓。
  backup_start_time = "03:00"
  # メンテナンスウィンドウは GCP staging と同じ値（火曜 11:00 UTC = 20:00 JST。仮置き）にする。
  # モジュール既定（月曜 19:00 UTC）は夜間停止の中にあり、止めている間に来たメンテナンスは
  # 次の起動で当たって、平日朝 9:00 の起動直後に走る。ウィンドウは 1 つの曜日しか持てないので、
  # 「平日 20:00 JST」という想定は火曜に置いた。staging の値が決まったらここも合わせる。
  # 窓は 20:00〜21:00 JST で、夜間停止（env:stop:gcp、平日 21:00 JST）の直前。更新は通常 5〜10 分なので
  # 重なるのは窓の終わりに始まった長いメンテナンスだけだが、停止と重なったときの挙動は未確認。
  maintenance_window_day  = 2
  maintenance_window_hour = 11
  instances = {
    # Azure 版の B_Standard_B1ms / AWS 版の db.t3.micro 相当。Test 環境はコスト優先のため最小構成。
    app-db = {
      tier              = "db-f1-micro"
      disk_size         = 10
      disk_type         = "PD_SSD"
      availability_type = "ZONAL" # Test 環境は HA 不要
    }
    analytics-catalog-db = {
      tier              = "db-f1-micro"
      disk_size         = 10
      disk_type         = "PD_SSD"
      availability_type = "ZONAL"
    }
  }
}

# 通常は無効（false）。AWS test の EMR と同じくアイドル自動削除でドリフトするため。
# クラスターは idle_delete_ttl で GCP 側が自動削除するが tfstate には残るため、
# 以降の apply が毎回クラスターを作り直そうとする（AWS も同じ理由で
# test の EMR を無効化済み）。ScalarDB Analytics を検証する間だけ true にし、
# 検証が終わったら false に戻す。scalardb_analytics_enabled より先に false にする。
dataproc = {
  enabled                           = false
  idle_delete_ttl                   = "3600s"         # 60 分アイドルで自動削除（AWS EMR の idle_timeout_seconds = 3600 に合わせた値）
  master_machine_type               = "n2-standard-4" # AWS EMR の m5.xlarge 相当
  worker_machine_type               = "n2-standard-4"
  worker_count                      = 2              # Dataproc 最小要件
  preemptible_worker_count          = 2              # Test 環境はコスト削減のため SPOT を活用
  image_version                     = "2.2-debian12" # Spark 3.5 / Scala 2.12 対応
  log_expiration_days               = 30             # AWS test 環境の log_retention_days に合わせた値
  analytics_spark_connector_version = "3.19.0"       # kubernetes 層の helm_charts.scalardb_analytics.image_tag と揃える（k8s の整合ガードが照合）。AWS test の 3.17.1 とは揃えない
}

# ScalarDB Analytics Server の内部 LB 用 IP を予約するか。
# 有効化は infra を先に apply し、その後 kubernetes 層の helm_charts.scalardb_analytics.enabled を true にする
# （逆順は kubernetes 層の整合ガードが止める）。無効化は kubernetes 層が先（scalardb-analytics.tf の冒頭）。
scalardb_analytics_enabled = true

# 監査ログのログベースアラート（audit-log-alerts.tf）。
# true だと apply が Secret の版（slack_token_secret_version）を読むので、版が無いと apply が落ちる。
# 作り直しでは setup-gcp-test.sh の bootstrap-alert-token が apply-infra の前に版を登録する（README）。
# slack_channel_name はボットを入れたチャンネル。GCP test は検証中の通知を個人の times に受ける
# （ボットを入れて到達を確かめたチャンネル）。検証用の置き方で、担当が替わる・共有のチャンネルに移すときは
# README の「監査ログのアラートの初回の手順」の 6 で替える。GCP staging の通知先は別に決める。
audit_log_alerts = {
  enabled                    = true
  slack_channel_name         = "#infra-alerts"
  slack_token_secret_version = 2 # 版 2 はローテーションの確認で登録（中身は版 1 と同じトークン）
  # 通知の送信失敗（トークンの失効・ボットの退出など）をメールで知らせる。
  # group（my-infra-operators）は使えない: メールの送信元（alerting-noreply@google.com）は組織の外で、
  # group の「投稿できるユーザー」が「組織全体」までしか選べない（「ウェブ上のすべてのユーザー」は管理者の設定で選べない）ため、
  # 受け付けられず届かない（GCP test で実測。同じ通知が個人宛には届いた）。
  failure_email = "admin@example.com"
}
