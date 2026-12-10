output "helm_release_id" {
  description = "ESO helm_release の id。他モジュールが CRD インストール完了を depends_on で待つために使用する。"
  value       = length(helm_release.this) > 0 ? helm_release.this[0].id : ""
}

output "namespace" {
  description = "このモジュールが作る namespace の名前。enabled = true なら namespace リソースから取るので、参照側に作成順の依存が付く。enabled = false でも値を返す。"
  value       = var.enabled ? kubernetes_namespace.this[0].metadata[0].name : local.namespace
}
