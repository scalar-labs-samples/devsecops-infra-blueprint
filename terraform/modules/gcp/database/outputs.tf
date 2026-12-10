# ============================================================
# Cloud SQL インスタンス
# ============================================================

output "instance_names" {
  description = "Cloud SQL インスタンス名のマップ。キーはインスタンスの論理名（instances マップのキー）。"
  value       = { for k, v in google_sql_database_instance.main : k => v.name }
}

output "instance_connection_names" {
  description = "Cloud SQL 接続名（PROJECT:REGION:INSTANCE 形式）のマップ。Cloud SQL Auth Proxy 使用時に指定する。"
  value       = { for k, v in google_sql_database_instance.main : k => v.connection_name }
}

output "psc_service_attachment_link" {
  description = "Cloud SQL インスタンスの PSC サービスアタッチメント URI のマップ。modules/gcp/network の google_compute_forwarding_rule.target にそのまま渡す（コンシューマ側リソースがこの値を参照する側であり、本モジュールは network モジュールを参照しない。/）。"
  value       = { for k, v in google_sql_database_instance.main : k => v.psc_service_attachment_link }
}

output "instance_engines" {
  description = "インスタンスの論理名 => 契約①の platform.databases[*].engine（\"postgresql\" | \"mysql\"）。実リソースの database_version から導出する。"
  value       = { for k, v in google_sql_database_instance.main : k => local.engine_by_version_prefix[split("_", v.database_version)[0]].engine }
}

output "instance_ports" {
  description = "インスタンスの論理名 => 接続ポート。実リソースの database_version から導出するため、database_version の validation を緩めてもポートが取り残されない。"
  value       = { for k, v in google_sql_database_instance.main : k => local.engine_by_version_prefix[split("_", v.database_version)[0]].port }
}

# ============================================================
# Database
# ============================================================

output "database_names" {
  description = "作成したデータベース名のマップ。キーはインスタンスの論理名。"
  value       = { for k, v in google_sql_database.main : k => v.name }
}

# ============================================================
# User
# ============================================================

output "user_names" {
  description = "作成した管理者ユーザー名のマップ。キーはインスタンスの論理名。"
  value       = { for k, v in google_sql_user.main : k => v.name }
}

# ============================================================
# Secret Manager
# ============================================================

# secret_id（短い名前）を返す。ESO の remoteRef.key も
# gcloud secrets versions access --secret= も短い名前を取るため、
# projects/<project>/secrets/<name> 形式（= .id）だと受け取り側で basename 相当の加工が要る。
output "secret_manager_secret_ids" {
  description = "管理者パスワードを保管する Secret Manager の secret ID（短い名前）のマップ。キーはインスタンスの論理名。ESO の remoteRef.key / gcloud secrets versions access --secret= にそのまま渡せる。読み取りには secret_readers への追加が別途必要。"
  value       = { for k, v in google_secret_manager_secret.db_master : k => v.secret_id }
}
