# ============================================================
# VPC フローログの保存先（Cloud Logging、90 日）
# ============================================================
# フローログは modules/gcp/network の enable_vpc_flow_logs で Cloud Logging に出る。既定の _Default
# バケットは 30 日で消えるので、専用バケットへ Log Sink で集めて 90 日残す
# （全環境 90 日の方針）。
#
# Kong のアクセスログは別のバケット（kong-access-logs.tf）に置く。LB のログは別の作業で足す。
#
# 所有者: Terraform（infra 層の state）。Sink の writer_identity への IAM は要らない
# （同じプロジェクトの Cloud Logging バケットへの Sink は、ログルーターが直接書く。このバケットへフローログが届いていることを確認した）。
#
# ⚠️ ログのバケット ID は削除後 7 日間は再利用できない（削除予約）。ID に random_id の接尾辞を付けて
#    いるので、teardown 後の作り直しは別の ID になり、予約に当たらない（README）。
# ⚠️ Sink は複製であり移動ではない。_Default にも同じログが 30 日残る（課金も二重）。

# ログのバケット ID は削除後 7 日間再利用できないため、作成ごとに変わる接尾辞を付ける。
# random_id は state に残る間は変わらず（通常の apply で再作成されない）、teardown で
# state ごと消えて作り直したときだけ新しい値になる。
resource "random_id" "flow_log_bucket" {
  byte_length = 2
}

locals {
  flow_log_bucket_id = "my-infra-${local.environment}-flow-logs-${random_id.flow_log_bucket.hex}"
}

resource "google_logging_project_bucket_config" "flow_logs" {
  project        = var.project_id
  location       = var.region
  bucket_id      = local.flow_log_bucket_id
  retention_days = var.flow_log.retention_days
  description    = "VPC フローログ（全環境 90 日の方針）"

  depends_on = [google_project_service.required]
}

resource "google_logging_project_sink" "flow_logs" {
  project     = var.project_id
  name        = "${local.flow_log_bucket_id}-sink"
  destination = "logging.googleapis.com/${google_logging_project_bucket_config.flow_logs.id}"
  filter      = "log_id(\"compute.googleapis.com/vpc_flows\")"

  # バケットは同じプロジェクトにあるので、writer identity に IAM を足さなくても届く（
  # my-infra-test-flow-logs-55a6 で当日のフローログを確認）。false を指定しても API は true を返し、
  # plan に true -> false の差分が出続けるため、実際の値の true に揃える
  unique_writer_identity = true
}
