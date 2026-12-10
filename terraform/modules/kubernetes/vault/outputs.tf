output "in_cluster_address" {
  description = "クラスター内から Vault に到達するアドレス。SecretStore を作る側に渡してハードコードの二重化を避ける。"
  value       = local.in_cluster_address
}

output "secret_store_name" {
  description = "作成した（または作成予定の）ClusterSecretStore の名前。ExternalSecret を作る各モジュールの secret_store_name にそのまま渡すことで、名前の一致をハードコードではなく参照で保証する。"
  value       = var.secret_store_name
}

output "namespace" {
  description = "このモジュールが作る namespace の名前。enabled = true なら namespace リソースから取るので、参照側に作成順の依存が付く。enabled = false でも値を返す。"
  value       = var.enabled ? kubernetes_namespace.this[0].metadata[0].name : local.namespace
}
