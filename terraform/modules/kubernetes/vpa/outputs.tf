output "namespace" {
  description = "Helm release を保管する namespace。enabled = true なら namespace リソースから取るので、参照側に作成順の依存が付く。enabled = false でも値を返す。"
  value       = var.enabled ? kubernetes_namespace.this[0].metadata[0].name : var.namespace
}
