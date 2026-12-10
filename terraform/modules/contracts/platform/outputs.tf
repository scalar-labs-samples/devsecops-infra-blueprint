# 型検査だけが目的の pass-through。呼び出し側の環境 root は、この module 経由で
# platform / platform_secrets を受け取ることで、キーの欠落・型の不一致を plan で検出する。

output "platform" {
  description = "検証済みの platform オブジェクト。"
  value       = var.platform
}

output "platform_secrets" {
  description = "検証済みの platform_secrets オブジェクト。"
  value       = var.platform_secrets
  sensitive   = true
}
