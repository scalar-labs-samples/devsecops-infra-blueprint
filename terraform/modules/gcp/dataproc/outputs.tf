output "cluster_name" {
  description = "Dataproc クラスター名。enabled = false のときは null。"
  value       = one(google_dataproc_cluster.main[*].name)
}

output "cluster_id" {
  description = "Dataproc クラスター ID（projects/PROJECT/regions/REGION/clusters/NAME 形式）。enabled = false のときは null。"
  value       = one(google_dataproc_cluster.main[*].id)
}

output "logs_bucket_name" {
  description = "Dataproc ログ用 GCS バケット名。enabled = false のときは null。"
  value       = one(google_storage_bucket.dataproc_logs[*].name)
}

output "logs_bucket_url" {
  description = "Dataproc ログ用 GCS バケット URL（gs://...）。enabled = false のときは null。"
  value       = one(google_storage_bucket.dataproc_logs[*].url)
}

output "service_account_email" {
  description = "Dataproc ノードに付与されるサービスアカウントの email。呼び出し元で追加ロールを付与する場合や actAs 権限の付与対象として使用する。enabled = false のときは null。"
  value       = one(google_service_account.dataproc[*].email)
}

output "temp_bucket_name" {
  description = "Dataproc 一時データ用 GCS バケット名。Spark / MapReduce 履歴ファイルの参照やコスト分析で使用する。enabled = false のときは null。"
  value       = one(google_storage_bucket.dataproc_temp[*].name)
}
