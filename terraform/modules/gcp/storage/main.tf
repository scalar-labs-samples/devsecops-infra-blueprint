locals {
  name_prefix = "my-infra-${var.environment}"
  labels = {
    environment = var.environment
    managed_by  = "terraform"
    project     = "infra"
  }
}

# ============================================================
# Analytics Metering Bucket
# ============================================================
# ScalarDB Analytics Server がメータリングデータを書くバケット。ほぼ追記で、上書きは直下の current だけ（月替わり）。
# バージョニング・ソフト削除を付けない代わりに、書き手（Analytics Server の GSA）に削除権限を渡すのは
# 月替わりで上書きされる直下の current 1 つだけにする（下の analytics_metering_writer / _current_overwrite）。
# 書き手の delete を広げるときは、この前提を見直す。
# 暗号化はデフォルト Google 管理キー。CMEK は Phase 4 KMS 完了後に追加予定。

resource "google_storage_bucket" "analytics_metering" {
  name                        = "${local.name_prefix}-analytics-metering"
  location                    = var.region
  project                     = var.project_id
  uniform_bucket_level_access = true
  public_access_prevention    = "enforced"
  force_destroy               = false
  labels                      = local.labels

  # ほぼ追記・短保持のためソフト削除を無効化（デフォルト 7 日保持によるコスト増を防ぐ）
  soft_delete_policy {
    retention_duration_seconds = 0
  }

  lifecycle_rule {
    action {
      type          = "SetStorageClass"
      storage_class = "NEARLINE"
    }
    condition {
      age = 30
    }
  }

  lifecycle_rule {
    action {
      type = "Delete"
    }
    condition {
      age = var.analytics_metering_lifecycle_days
    }
  }
}

# ScalarDB Analytics Server のメータリングの書き込み先。project スコープにせずこのバケットにだけ付ける。
# AWS（scalardb-analytics-metering-iam の Put/Get/List）に対応する組。メータリング本体の JSON は毎回新しい名前で、
# 当月ディレクトリの <月>/_PREVIOUS（中身は前月名）は月替わりの最初の書き込みでだけ作るので delete は要らない
# （AWS test の connector 3.17.1 / aws-s3 で実測。GCS の 3.19.0 での確認の Step 3）。storage.buckets.get（GetBucketLocation 相当）は
# この組に無く、要るかの Step 1 で確かめる。作り直し時の扱いは velero_object_user と同じ。
resource "google_storage_bucket_iam_member" "analytics_metering_writer" {
  for_each = var.analytics_metering_writer_enabled ? toset(["roles/storage.objectCreator", "roles/storage.objectViewer"]) : toset([])

  bucket = google_storage_bucket.analytics_metering.name
  role   = each.value
  member = "serviceAccount:${var.analytics_metering_service_account_email}"

  lifecycle {
    replace_triggered_by = [google_storage_bucket.analytics_metering.id]
  }
}

# 直下の current（中身は当月の YYYY-MM）は、月が変わった最初の書き込みで上書きされる。GCS の上書きは
# storage.objects.delete が要るため、objectUser をこのオブジェクトだけに条件付きで付ける（AWS test で実測。
# 条件なしの組だけだと、有効化した月は通り、翌月の最初の書き込みで 403 になる）。
# current がバケット直下なのは metering.storage.prefix を設定していないから。設定すると条件式が外れるので、
# environments/gcp/test/kubernetes の整合ガード（prefix の検査）が plan で止める。
resource "google_storage_bucket_iam_member" "analytics_metering_current_overwrite" {
  count = var.analytics_metering_writer_enabled ? 1 : 0

  bucket = google_storage_bucket.analytics_metering.name
  role   = "roles/storage.objectUser"
  member = "serviceAccount:${var.analytics_metering_service_account_email}"

  condition {
    title       = "metering-current-only"
    description = "ScalarDB Analytics のメータリングが月替わりで上書きする current だけ"
    expression  = "resource.name == \"projects/_/buckets/${google_storage_bucket.analytics_metering.name}/objects/current\""
  }

  lifecycle {
    replace_triggered_by = [google_storage_bucket.analytics_metering.id]
  }
}

# 既定付与 projectViewer: legacyObjectReader を外し、roles/viewer の CI plan SA から読めなくする（velero と同じ）。
# Editor / Owner 経由で読める経路は残る（velero_no_project_viewer_read のコメントを参照）。
resource "google_storage_bucket_iam_binding" "analytics_metering_no_project_viewer_read" {
  bucket  = google_storage_bucket.analytics_metering.name
  role    = "roles/storage.legacyObjectReader"
  members = []

  lifecycle {
    replace_triggered_by = [google_storage_bucket.analytics_metering.id]
  }
}

# ============================================================
# VPC Flow Logs Bucket（enable_vpc_flow_logs_bucket = true の場合のみ）
# ============================================================
# AWS では VPC Flow Logs が S3 に直接書き込まれるが、GCP では
# Cloud Logging → Log Sink → GCS の経路をたどる。
# test の VPC Flow Logs は本バケットを使わず Cloud Logging のバケットへ集める
# （environments/gcp/test/infra/flow-logs.tf）。本バケットは監査ログ等の Sink（Phase 8）用に残す。

resource "google_storage_bucket" "vpc_flow_logs" {
  count = var.enable_vpc_flow_logs_bucket ? 1 : 0

  name                        = "${local.name_prefix}-vpc-flow-logs"
  location                    = var.region
  project                     = var.project_id
  uniform_bucket_level_access = true
  public_access_prevention    = "enforced"
  force_destroy               = false
  labels                      = local.labels

  # Log Sink からの追記専用・ライフサイクルで保持管理するためソフト削除を無効化
  soft_delete_policy {
    retention_duration_seconds = 0
  }

  lifecycle_rule {
    action {
      type          = "SetStorageClass"
      storage_class = "NEARLINE"
    }
    condition {
      age = 30
    }
  }

  lifecycle_rule {
    action {
      type = "Delete"
    }
    condition {
      age = 365
    }
  }
}

# ============================================================
# Cloud Audit Logs Bucket（enable_audit_logs_bucket = true の場合のみ）
# ============================================================
# AWS CloudTrail 相当。Cloud Audit Logs を Log Sink 経由で長期保管する。
# Log Sink と書き込み権限は modules/gcp/audit-logging が作る。

resource "google_storage_bucket" "audit_logs" {
  count = var.enable_audit_logs_bucket ? 1 : 0

  name                        = "${local.name_prefix}-audit-logs"
  location                    = var.region
  project                     = var.project_id
  uniform_bucket_level_access = true
  public_access_prevention    = "enforced"
  force_destroy               = false
  labels                      = local.labels

  # Log Sink からの追記専用・audit_log_retention_days でライフサイクル管理するためソフト削除を無効化
  # TODO(Phase 8): コンプライアンス要件に応じて retention_policy（WORM）の採否を検討する
  soft_delete_policy {
    retention_duration_seconds = 0
  }

  lifecycle_rule {
    action {
      type          = "SetStorageClass"
      storage_class = "NEARLINE"
    }
    condition {
      age = 90
    }
  }

  lifecycle_rule {
    action {
      type = "Delete"
    }
    condition {
      age = var.audit_log_retention_days
    }
  }
}

# バケット作成時の既定付与 projectViewer: legacyObjectReader を外す。残すと roles/viewer を持つ全ブランチ用の
# CI の plan SA が監査ログ（誰が何をしたか）を読める。velero_no_project_viewer_read と同じ。
# ⚠️ 塞がるのは projectViewer の経路だけ。projectEditor / projectOwner → legacyObjectOwner は残る。
resource "google_storage_bucket_iam_binding" "audit_logs_no_project_viewer_read" {
  count = var.enable_audit_logs_bucket ? 1 : 0

  bucket  = google_storage_bucket.audit_logs[count.index].name
  role    = "roles/storage.legacyObjectReader"
  members = []

  lifecycle {
    replace_triggered_by = [google_storage_bucket.audit_logs[count.index].id]
  }
}

# ============================================================
# Velero Backup Bucket（enable_velero_bucket = true の場合のみ）
# ============================================================
# GKE ワークロード（K8s リソース定義・PV スナップショット）のバックアップ先。
# バックアップには K8s Secret が base64 エンコードで含まれる。AWS 版は SSE-KMS で読み手を絞るが、
# GCS の CMEK は鍵をサービスエージェントが使うため読み手を絞れない。GCP 版は Google 管理キーのまま、
# 下の IAM で CI の plan SA の経路だけを塞ぐ（残る経路は velero_no_project_viewer_read を参照）。
# バージョニングを有効化し、旧バージョンを 30 日で削除することでストレージコストを抑制する。

resource "google_storage_bucket" "velero" {
  count = var.enable_velero_bucket ? 1 : 0

  name                        = "${local.name_prefix}-velero-backups"
  location                    = var.region
  project                     = var.project_id
  uniform_bucket_level_access = true
  public_access_prevention    = "enforced"
  force_destroy               = false
  labels                      = local.labels

  # バックアップの安全網としてソフト削除 7 日（GCS デフォルト）を明示的に維持する
  soft_delete_policy {
    retention_duration_seconds = 604800 # 7 日
  }

  versioning {
    enabled = true
  }

  lifecycle_rule {
    action {
      type = "Delete"
    }
    condition {
      age        = var.velero_backup_retention_days
      with_state = "LIVE"
    }
  }

  # GCS の age はオブジェクト作成時点起算のため、AWS の noncurrent_version_expiration と等価にするには
  # days_since_noncurrent_time（noncurrent 化してからの経過日数）を使う必要がある。
  # 30 日は AWS 版（modules/aws/storage）とのパリティを優先した値。Velero は noncurrent 版を
  # 参照しないため誤削除の安全網にしかならないが、Secret 入りバックアップの読み手を減らす本体は
  # 保持日数の短縮ではなく、ノード SA を専用化して Editor 相当の権限を持たせないことなので、ここは 3 クラウドで揃えたままにする。
  lifecycle_rule {
    action {
      type = "Delete"
    }
    condition {
      days_since_noncurrent_time = 30
      with_state                 = "ARCHIVED"
    }
  }

  # Velero は大容量バックアップをマルチパートで送信するため、Pod 停止時に
  # 不完全なパーツが蓄積しストレージコストが増加する。7 日で強制 abort する。
  # Azure は AbortIncompleteMultipartUpload をサポートしないため省略されたが、
  # GCS は AWS 同様にサポートするため明示的に設定する。
  lifecycle_rule {
    action {
      type = "AbortIncompleteMultipartUpload"
    }
    condition {
      age = 7
    }
  }
}

# Velero の書き込み先。project スコープにせずこのバケットにだけ付ける。velero-plugin-for-gcp が使うのは
# storage.objects.create/delete/get/list のみ。README の objectAdmin との差はオブジェクト単位の IAM と
# 保持ポリシーの変更で、UBLA では使わないため objectUser にする。スナップショットは CSI 経由のため
# compute 系ロールは付けない。
#
# バケット名は固定のため、作り直しても bucket の値が変わらず IAM は置き換わらない。
# 作り直すと既定付与が戻り、objectUser も消えたままになるので、置き換えを引き金にする
# （置き換え時は id が未確定になる。in-place 更新では発火しない）。
resource "google_storage_bucket_iam_member" "velero_object_user" {
  count = var.enable_velero_bucket ? 1 : 0

  bucket = google_storage_bucket.velero[count.index].name
  role   = "roles/storage.objectUser"
  member = "serviceAccount:${var.velero_service_account_email}"

  lifecycle {
    replace_triggered_by = [google_storage_bucket.velero[count.index].id]
  }
}

# バケット作成時の既定付与 projectViewer: legacyObjectReader を外す。残すと roles/viewer を持つ
# CI の plan SA がバックアップを読める。members = [] でこのロールだけが空になる。
#
# ⚠️ 塞がるのは projectViewer の経路だけ。既定付与 projectEditor / projectOwner →
# legacyObjectOwner は残るため、Editor / Owner を持つ主体からは読める。GKE ノードは専用 SA
# （roles/container.defaultNodeServiceAccount のみ）に移すので、ノードプールが入れ替わった後は
# hostNetwork の Pod 経由の経路は閉じる（apply 前のノードは旧 SA のまま）。
resource "google_storage_bucket_iam_binding" "velero_no_project_viewer_read" {
  count = var.enable_velero_bucket ? 1 : 0

  bucket  = google_storage_bucket.velero[count.index].name
  role    = "roles/storage.legacyObjectReader"
  members = []

  lifecycle {
    replace_triggered_by = [google_storage_bucket.velero[count.index].id]
  }
}

# ============================================================
# Loki Logs Bucket（enable_loki_bucket = true の場合のみ）
# ============================================================
# Grafana Loki のログストレージ。Staging 環境でのみ有効化。
# ログデータは追記専用のためバージョニング不要。
# Kong のアクセスログ以外は compactor が 7 日で消し、NEARLINE は最低 30 日分課金されるので遷移は行わず直接削除。

resource "google_storage_bucket" "loki" {
  count = var.enable_loki_bucket ? 1 : 0

  name                        = "${local.name_prefix}-loki-logs"
  location                    = var.region
  project                     = var.project_id
  uniform_bucket_level_access = true
  public_access_prevention    = "enforced"
  force_destroy               = false
  labels                      = merge(local.labels, { service = "loki" })

  # compactor が消したチャンクをソフト削除で 7 日残さないよう無効化（コスト増を防ぐ）
  soft_delete_policy {
    retention_duration_seconds = 0
  }

  lifecycle_rule {
    action {
      type = "Delete"
    }
    condition {
      age = var.loki_log_retention_days
    }
  }

  # chunk 書き込み途中に Pod が停止した場合のパーツ蓄積を防ぐ。
  lifecycle_rule {
    action {
      type = "AbortIncompleteMultipartUpload"
    }
    condition {
      age = 1
    }
  }
}

# ============================================================
# Tempo Traces Bucket（enable_tempo_bucket = true の場合のみ）
# ============================================================
# Grafana Tempo の分散トレースストレージ。Staging 環境でのみ有効化。
# トレースデータは追記専用のためバージョニング不要。
# 保持期間が短いため NEARLINE 遷移は行わず直接削除。

resource "google_storage_bucket" "tempo" {
  count = var.enable_tempo_bucket ? 1 : 0

  name                        = "${local.name_prefix}-tempo-traces"
  location                    = var.region
  project                     = var.project_id
  uniform_bucket_level_access = true
  public_access_prevention    = "enforced"
  force_destroy               = false
  labels                      = merge(local.labels, { service = "tempo" })

  # 短保持（tempo_trace_retention_days）のためソフト削除を無効化（デフォルト 7 日保持によるコスト増を防ぐ）
  soft_delete_policy {
    retention_duration_seconds = 0
  }

  lifecycle_rule {
    action {
      type = "Delete"
    }
    condition {
      age = var.tempo_trace_retention_days
    }
  }

  # chunk 書き込み途中に Pod が停止した場合のパーツ蓄積を防ぐ。
  lifecycle_rule {
    action {
      type = "AbortIncompleteMultipartUpload"
    }
    condition {
      age = 1
    }
  }
}
