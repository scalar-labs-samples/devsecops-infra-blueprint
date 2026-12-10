output "namespace" {
  description = "このモジュールが作る namespace の名前。enabled = true なら namespace リソースから取るので、参照側に作成順の依存が付く。enabled = false でも値を返す。"
  value       = var.enabled ? kubernetes_namespace.this[0].metadata[0].name : local.namespace
}
