output "namespace" {
  description = "monitoring コンポーネント（node-exporter / kube-state-metrics / Alloy）がデプロイされている namespace。create_namespace = false の環境ではこのモジュールが作らないため、kube-prometheus-stack が作る同名の namespace を指す。"
  value       = var.enabled && var.create_namespace ? kubernetes_namespace.this[0].metadata[0].name : "monitoring"
}
