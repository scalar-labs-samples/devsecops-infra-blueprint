# ============================================================
# データアクセスログの有効化と GCS への Sink
# ============================================================
# AWS の CloudTrail の読み取り側に当たる記録。GCP は既定で管理操作（Admin Activity）しか残らず、
# 誰がどのトークンを発行したか・どのオブジェクトを読んだかは、ここで有効にしないと残らない。
#
# 所有者: Terraform（呼び出す環境の infra 層の state）。
#
# ⚠️ google_project_iam_audit_config はサービス単位で authoritative。同じプロジェクトで手や別の root が
#    同じサービスの設定を持っていると、この apply で上書きされる（リポジトリ内に他の持ち主は無い。
#    手で入れた設定があるかは apply 前に gcloud projects get-iam-policy で確かめる）。
# ⚠️ 送り先のバケットは呼び出し側が作る。バケットの保持（90 日で NEARLINE、400 日で削除）は
#    modules/gcp/storage の audit_logs が持つ。
# ⚠️ Sink は複製であり移動ではない。_Default にも同じログが 30 日残る。

resource "google_project_iam_audit_config" "data_access" {
  for_each = var.services

  project = var.project_id
  service = each.value

  dynamic "audit_log_config" {
    for_each = var.log_types
    content {
      log_type = audit_log_config.value
    }
  }
}

locals {
  # 記録のサービス名。iamcredentials は audit config では iam.googleapis.com に含まれ、記録には iamcredentials の名前で残る
  # （https://docs.cloud.google.com/iam/docs/audit-logging/audit-logging-iamcreds）。
  logged_service_names = setunion(
    var.services,
    contains(var.services, "iam.googleapis.com") ? ["iamcredentials.googleapis.com"] : [],
  )

  # サービスを有効にした記録だけを送る。data_access のログ名で絞るだけだと、既定で出る BigQuery が混ざる。
  sink_filter = <<-EOT
    log_id("cloudaudit.googleapis.com/data_access") AND protoPayload.serviceName=(${join(" OR ", [for s in sort(tolist(local.logged_service_names)) : "\"${s}\""])})
  EOT
}

resource "google_logging_project_sink" "data_access" {
  project     = var.project_id
  name        = var.sink_name
  destination = "storage.googleapis.com/${var.bucket_name}"
  filter      = trimspace(local.sink_filter)

  # GCS への Sink は writer identity に書き込み権限が要る。false を指定しても API は true を返し plan に差分が出続ける
  # （flow-logs.tf と同じ）。
  unique_writer_identity = true

  depends_on = [google_project_iam_audit_config.data_access]
}

# バケット名は固定のため、作り直しても bucket の値が変わらず IAM は置き換わらない。バケットが置き換わると
# 付与が消えたまま Sink が書けなくなるので、バケットの id（置き換え時は未確定になる）を持つ terraform_data を
# 置き換えの引き金にする（modules/gcp/storage の velero_object_user と同じ。in-place 更新では発火しない）。
resource "terraform_data" "bucket_generation" {
  input = var.bucket_id
}

# Sink が書く権限は、このバケットにだけ付ける（プロジェクトには付けない）。追記だけなので objectCreator。
resource "google_storage_bucket_iam_member" "sink_writer" {
  bucket = var.bucket_name
  role   = "roles/storage.objectCreator"
  member = google_logging_project_sink.data_access.writer_identity

  lifecycle {
    replace_triggered_by = [terraform_data.bucket_generation]
  }
}
