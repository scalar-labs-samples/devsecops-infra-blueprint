output "slack_token_secret_id" {
  description = "Slack トークンを入れる Secret Manager の secret ID（短い名前）。値は手で登録する: printf %s \"$TOKEN\" | gcloud secrets versions add <この値> --data-file=-"
  value       = google_secret_manager_secret.slack_token.secret_id
}

output "notification_channel_id" {
  description = "Slack の通知チャネルの ID（projects/<project>/notificationChannels/<id>）。同じチャンネルに通知する他のアラートポリシー（アップグレード通知・第 2 段の失敗通知など）が参照する。enable_alerts = false の間は null。"
  value       = one(google_monitoring_notification_channel.slack[*].id)
}

output "alert_policy_ids" {
  description = "ログベースアラートの ID のマップ（キーは L-1〜L-5）。"
  value       = { for k, p in google_monitoring_alert_policy.audit : k => p.id }
}
