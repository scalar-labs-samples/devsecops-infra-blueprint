locals {
  name_prefix = "my-infra-${var.environment}"
  common_labels = {
    environment = var.environment
    managed_by  = "terraform"
    project     = "infra"
  }

  # dataproc GSA は production でちょうど 30 文字（余白 0）。
  known_environments      = toset(concat(["test", "staging", "production"], [var.environment]))
  dataproc_sa_account_ids = { for env in local.known_environments : env => "my-infra-${env}-dataproc" }
  dataproc_sa_account_id_violations = [
    for env, name in local.dataproc_sa_account_ids :
    "${env} → \"${name}\"（${length(name)} 文字）"
    if !(can(regex("^[a-z][-a-z0-9]*[a-z0-9]$", name)) && length(name) >= 6 && length(name) <= 30)
  ]
}

# ============================================================
# Dataproc 専用サービスアカウント
# ============================================================
# デフォルト Compute Engine SA（Editor 相当）を避け最小権限で運用する。
# roles/dataproc.worker: Dataproc ノードの動作に必要な最小ロール。

resource "google_service_account" "dataproc" {
  count = var.enabled ? 1 : 0

  account_id   = "${local.name_prefix}-dataproc"
  display_name = "Dataproc SA (${var.environment})"
  project      = var.project_id

  lifecycle {
    precondition {
      condition     = length(local.dataproc_sa_account_id_violations) == 0
      error_message = "Dataproc SA の account_id が GCP の規約（6〜30 文字、英小文字始まり、英数字とハイフンのみ）を満たさない環境があります: ${join("、", local.dataproc_sa_account_id_violations)}。name_prefix（my-infra-<environment>）か \"-dataproc\" サフィックスを見直してください。"
    }
  }
}

resource "google_project_iam_member" "dataproc_worker" {
  count = var.enabled ? 1 : 0

  project = var.project_id
  role    = "roles/dataproc.worker"
  member  = "serviceAccount:${google_service_account.dataproc[0].email}"
}

resource "google_service_account_iam_member" "dataproc_sa_user" {
  for_each = var.enabled ? toset(var.cluster_creator_members) : toset([])

  service_account_id = google_service_account.dataproc[0].name
  role               = "roles/iam.serviceAccountUser"
  member             = each.value
}

# actAs は付与直後には通らない（GCP の IAM 伝播）。depends_on だけでは初回 apply が
# 400 で落ちるため作成時のみ待つ。公式は「通常 2 分、7 分以上もありうる」
# （https://docs.cloud.google.com/iam/docs/access-change-propagation）なので、
# 通常値に合わせるだけで保証ではない（落ちたら再 apply で通る）。
# triggers: SA の作り直し・付与先の変更でバインディングが作り直されたときに待ち直す。
resource "time_sleep" "iam_propagation" {
  count = var.enabled ? 1 : 0

  create_duration = "120s"

  triggers = {
    service_account = google_service_account.dataproc[0].email
    creators        = join(",", sort(var.cluster_creator_members))
  }

  depends_on = [
    google_project_iam_member.dataproc_worker,
    google_service_account_iam_member.dataproc_sa_user,
    google_storage_bucket_iam_member.dataproc_logs_object_admin,
    google_storage_bucket_iam_member.dataproc_temp_object_admin,
  ]
}

resource "google_storage_bucket_iam_member" "dataproc_logs_object_admin" {
  count = var.enabled ? 1 : 0

  bucket = google_storage_bucket.dataproc_logs[0].name
  role   = "roles/storage.objectAdmin"
  member = "serviceAccount:${google_service_account.dataproc[0].email}"
}

# ============================================================
# Dataproc ログ用 GCS バケット
# ============================================================
# Spark ジョブログの保管先。AWS EMR の専用 S3 ログバケット相当。

resource "google_storage_bucket" "dataproc_logs" {
  count = var.enabled ? 1 : 0

  name                        = "${var.project_id}-dataproc-logs"
  location                    = var.region
  project                     = var.project_id
  uniform_bucket_level_access = true
  public_access_prevention    = "enforced"
  # ログが残った状態でも terraform destroy が失敗しないよう true にする（AWS EMR モジュールと同様）
  force_destroy = true

  labels = local.common_labels

  # ジョブドライバ出力配下のみ削除。クラスター config ファイル等を誤削除しないようプレフィックスで限定する。
  # 公式 staging バケットのジョブ出力は google-cloud-dataproc-metainfo/ 以下に保存される。
  lifecycle_rule {
    condition {
      age            = var.log_expiration_days
      matches_prefix = ["google-cloud-dataproc-metainfo/"]
    }
    action {
      type = "Delete"
    }
  }
}

# ============================================================
# Dataproc 一時データ用 GCS バケット
# ============================================================
# temp_bucket 未指定時は Dataproc が自動生成するバケットを使うが、
# そのバケットは本モジュールの lifecycle や public_access_prevention 管理外になる。
# 明示管理することで uniform_bucket_level_access・enforced・ライフサイクルを統一する。

resource "google_storage_bucket" "dataproc_temp" {
  count = var.enabled ? 1 : 0

  name                        = "${var.project_id}-dataproc-temp"
  location                    = var.region
  project                     = var.project_id
  uniform_bucket_level_access = true
  public_access_prevention    = "enforced"
  force_destroy               = true

  labels = local.common_labels

  lifecycle_rule {
    condition {
      age = var.temp_expiration_days
    }
    action {
      type = "Delete"
    }
  }
}

resource "google_storage_bucket_iam_member" "dataproc_temp_object_admin" {
  count = var.enabled ? 1 : 0

  bucket = google_storage_bucket.dataproc_temp[0].name
  role   = "roles/storage.objectAdmin"
  member = "serviceAccount:${google_service_account.dataproc[0].email}"
}

# ============================================================
# Dataproc 用ファイアウォールルール
# ============================================================
# Dataproc はクラスター内ノード間の全ポート通信を必要とする。
# カスタム VPC ではデフォルトで閉じているため明示的に開ける。
# 公式: https://cloud.google.com/dataproc/docs/concepts/configuring-clusters/network
#
# 注意: このルールは本モジュール単体で完結するための自己完結ルール。
# modules/gcp/network の fw-internal（private_subnet + gke_pods を source に全 TCP/UDP 許可）が
# 配線済みの環境では、GKE ノード/Pod → Dataproc ノードへの全ポート到達は
# fw-internal によって既に許可されており、本ルールは冗長になる。
# GKE からの分離が必要な場合は network モジュール側（fw-internal へのターゲット付与）で対処すること。

resource "google_compute_firewall" "dataproc_internal" {
  count = var.enabled ? 1 : 0

  name    = "${local.name_prefix}-dataproc-internal"
  network = var.network
  project = var.project_id

  description = "Dataproc クラスター内ノード間通信（自己完結ルール）"

  allow {
    protocol = "tcp"
    ports    = ["0-65535"]
  }

  allow {
    protocol = "udp"
    ports    = ["0-65535"]
  }

  allow {
    protocol = "icmp"
  }

  source_tags = ["dataproc-node"]
  target_tags = ["dataproc-node"]
}

# ============================================================
# Dataproc クラスター
# ============================================================
# ScalarDB Analytics の Spark 実行基盤。AWS EMR クラスター相当。
# GCP では Dataproc クラスターは VPC 内サブネットに直接デプロイされるため、
# GKE 上の ScalarDB Analytics サーバーへ VPC 内プライベート通信が可能。

resource "google_dataproc_cluster" "main" {
  count = var.enabled ? 1 : 0

  name    = "${local.name_prefix}-dataproc"
  region  = var.region
  project = var.project_id

  labels = local.common_labels

  cluster_config {
    staging_bucket = google_storage_bucket.dataproc_logs[0].name
    temp_bucket    = google_storage_bucket.dataproc_temp[0].name

    gce_cluster_config {
      subnetwork = var.subnetwork
      zone       = var.zone != "" ? var.zone : null

      # 内部 IP のみ使用（パブリック IP 不要）
      internal_ip_only = true

      service_account = google_service_account.dataproc[0].email

      # Dataproc は cloud-platform を指定しても既定スコープ3本を API 側で足すため、
      # cloud-platform だけ書くと差分が消えず毎回 ForceNew になる（実測 ）。
      # provider が正規化するのは既知の別名（cloud-platform / storage-rw 等）だけなので、
      # 取り違えの余地が無いフル URL で書く。省略すると cloud-platform が外れる。
      # 下3本は API が足す既定スコープ。実体はこれで引ける:
      #   gcloud dataproc clusters describe CLUSTER --region REGION --project PROJECT \
      #     --format="value(config.gceClusterConfig.serviceAccountScopes)"
      service_account_scopes = [
        "https://www.googleapis.com/auth/cloud-platform",
        "https://www.googleapis.com/auth/cloud.useraccounts.readonly",
        "https://www.googleapis.com/auth/devstorage.read_write",
        "https://www.googleapis.com/auth/logging.write",
      ]

      # dataproc_internal ファイアウォールルールのターゲット
      tags = ["dataproc-node"]
    }

    master_config {
      num_instances = 1
      machine_type  = var.master_machine_type

      disk_config {
        boot_disk_type    = "pd-standard"
        boot_disk_size_gb = 100
      }
    }

    worker_config {
      num_instances = var.worker_count
      machine_type  = var.worker_machine_type

      disk_config {
        boot_disk_type    = "pd-standard"
        boot_disk_size_gb = 100
      }
    }

    # Preemptible（SPOT）ワーカー。Test 環境はコスト削減のため活用可。
    # preemptibility のデフォルトは SPOT（実行時間上限なし）。旧世代 PREEMPTIBLE は 24 時間上限あり。
    preemptible_worker_config {
      num_instances  = var.preemptible_worker_count
      preemptibility = var.preemptibility

      # 未指定時はプロバイダー既定の 500GB になるため明示する
      disk_config {
        boot_disk_type    = "pd-standard"
        boot_disk_size_gb = 100
      }
    }

    software_config {
      image_version = var.image_version

      # ScalarDB Analytics Spark コネクタの設定。
      # analytics_server_host が未設定の場合はスキップ。
      # プロパティキーは公式ドキュメント準拠:
      # https://scalardb.scalar-labs.com/docs/latest/scalardb-analytics/deployment/?cloud-service=dataproc
      override_properties = var.analytics_server_host != "" ? {
        "spark:spark.jars.packages"                                                  = "com.scalar-labs:scalardb-analytics-spark-all-${var.spark_version}_${var.scala_version}:${var.analytics_spark_connector_version}"
        "spark:spark.extraListeners"                                                 = "com.scalar.db.analytics.spark.metering.ScalarDbAnalyticsListener"
        "spark:spark.sql.catalog.${var.analytics_catalog_name}"                      = "com.scalar.db.analytics.spark.ScalarDbAnalyticsCatalog"
        "spark:spark.sql.catalog.${var.analytics_catalog_name}.server.host"          = var.analytics_server_host
        "spark:spark.sql.catalog.${var.analytics_catalog_name}.server.catalog.port"  = tostring(var.analytics_catalog_port)
        "spark:spark.sql.catalog.${var.analytics_catalog_name}.server.metering.port" = tostring(var.analytics_metering_port)
      } : {}
    }

    # アイドル自動削除（AWS EMR の auto_termination_policy 相当）。
    # 自動削除後は tfstate と実体が乖離し次の apply で再作成 diff が出る（AWS EMR と同じ挙動）。
    dynamic "lifecycle_config" {
      for_each = var.idle_delete_ttl != "" ? [1] : []
      content {
        idle_delete_ttl = var.idle_delete_ttl
      }
    }
  }

  # time_sleep が IAM 4本すべてを待ってから解放する。
  depends_on = [time_sleep.iam_propagation]
}
