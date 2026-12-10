output "sink_writer_identity" {
  description = "Sink の書き込み用 ID。バケットの IAM を呼び出し側でも調べるときに使う。"
  value       = google_logging_project_sink.data_access.writer_identity
}

output "sink_filter" {
  description = "Sink の filter。陰性対照（有効にしていないサービスが入らないこと）の確認に使う。"
  value       = google_logging_project_sink.data_access.filter
}

output "audited_services" {
  description = "データアクセスログを有効にしたサービス。"
  value       = sort(tolist(var.services))
}
