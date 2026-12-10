# ============================================================
# Kong のアクセスログの保存先（Cloud Logging、90 日）
# ============================================================
# test は日常の確認を GitLab Observability に一本化している。GitLab Observability は保持期間の
# 記載が無く（beta・SLA なし）90 日を保証できないため、90 日分は入れておくだけの置き場を別に持つ
# （全環境 90 日の方針）。
#
# 書き込むのは Alloy。Alloy が秘密を伏せた後（stage.replace の後）の Kong の proxy の行だけを、
# Telemetry API（OTLP）経由でログ名 local.kong_access_log_id に書く。kubernetes 層は output の
# kong_access_log_id を読んで Alloy の gcp.log_name に入れるので、名前はここが唯一の定義になる。
# 普段は読まず、調べるときだけ Log Analytics（SQL）で読む。
#
# GCS ではなく Cloud Logging に置く理由: Alloy に GCS へ出す部品が無い。Kong のログはもともと
# GKE のエージェントが _Default に取り込んでおり（取り込みは課金済み）、下の除外で _Default から
# 外して移すので、増えるのは 30 日を超える分の保管料だけになる。
#
# 所有者: Terraform（infra 層の state）。権限は global/gcp の ci_apply_permissions（logging.buckets.* /
# logging.sinks.* / logging.exclusions.*）。global は CI から apply しないので、main に入れる前にローカルで apply する。
#
# ⚠️ この層の apply（_Default からの除外）から kubernetes 層の apply（Alloy が送り始める）までの間、
#    Kong の proxy のログは Cloud Logging に残らない（GitLab Observability には残る）。2 つの apply は続けて行う。
#
# ⚠️ この apply より前に _Default に入った伏せる前の行は、除外では消えず 30 日の保持期限まで残る（README）。
#
# ⚠️ ログのバケット ID は削除後 7 日間は再利用できない。flow-logs.tf と同じく random_id の接尾辞を付ける。
# ⚠️ enable_analytics は一度有効にすると無効に戻せない（バケットの作り直しになる）。

locals {
  # Alloy の gcp.log_name・Sink の filter・_Default の除外がこの値を共有する（kubernetes 層へは output で渡す）。
  kong_access_log_id = "kong-access"
}

resource "random_id" "kong_access_log_bucket" {
  byte_length = 2
}

locals {
  kong_access_log_bucket_id = "my-infra-${local.environment}-kong-access-logs-${random_id.kong_access_log_bucket.hex}"
}

resource "google_logging_project_bucket_config" "kong_access_logs" {
  project        = var.project_id
  location       = var.region
  bucket_id      = local.kong_access_log_bucket_id
  retention_days = var.kong_access_log_retention_days
  description    = "Kong のアクセスログ（Alloy が秘密を伏せた後の行。全環境 90 日の方針）"

  # 調べるときに SQL（Log Analytics）で読むため。Log Analytics での検索に追加の料金は掛からない
  enable_analytics = true

  depends_on = [google_project_service.required]
}

resource "google_logging_project_sink" "kong_access_logs" {
  project     = var.project_id
  name        = "${local.kong_access_log_bucket_id}-sink"
  destination = "logging.googleapis.com/${google_logging_project_bucket_config.kong_access_logs.id}"
  filter      = "log_id(\"${local.kong_access_log_id}\")"

  # バケットは同じプロジェクトにあるので、writer identity に IAM を足さなくても届く（
  # my-infra-test-flow-logs-55a6 で当日のフローログを確認）。false を指定しても API は true を返し、
  # plan に true -> false の差分が出続けるため、実際の値の true に揃える
  unique_writer_identity = true
}

# _Default（30 日）から Kong の proxy のログを外す。外すのは 2 系統。
#   1. GKE のエージェントが取り込む Kong の proxy コンテナの stdout / stderr。Alloy を通らないので
#      秘密が伏せられていない。日常の確認は GitLab Observability、90 日分は上のバケットが持つので要らない
#   2. Alloy が書く伏せた後の行（ログ名 kong-access）。_Default にも入ると取り込みが二重に課金される
# 除外はこの _Default への複製を止めるだけで、上の Sink には効かない（Sink ごとに独立して評価される）。
resource "google_logging_project_exclusion" "kong_proxy_from_default" {
  project     = var.project_id
  name        = "my-infra-${local.environment}-kong-proxy-from-default"
  description = "Kong の proxy のログを _Default に残さない（伏せる前の行と、kong-access バケットとの二重取り込みを避ける）。"
  filter      = "log_id(\"${local.kong_access_log_id}\") OR (resource.type=\"k8s_container\" AND resource.labels.namespace_name=\"kong\" AND resource.labels.container_name=\"proxy\")"

  depends_on = [google_project_service.required]
}
