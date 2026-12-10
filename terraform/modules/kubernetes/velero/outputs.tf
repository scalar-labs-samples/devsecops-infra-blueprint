output "namespace" {
  description = "Velero を置く namespace の名前。enabled = true なら helm_release から取るので、参照側に作成順の依存が付く。enabled = false でも値を返す。"
  value       = var.enabled ? helm_release.velero[0].namespace : var.namespace
}

output "snapshot_controller_namespace" {
  description = "snapshot-controller を置く namespace の名前。namespace と同じく enabled = true なら helm_release から取る。"
  value       = var.enabled ? helm_release.snapshot_controller[0].namespace : local.snapshot_controller_namespace
}
