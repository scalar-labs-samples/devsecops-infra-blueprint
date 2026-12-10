# ============================================================
# KeyRing
# ============================================================

output "key_ring_id" {
  description = "KeyRing ID（他モジュールからの参照用）"
  value       = google_kms_key_ring.main.id
}

output "key_ring_name" {
  description = "KeyRing 名。Vault の gcpckms seal は project / region / key_ring / crypto_key を分解して受け取るため名前単体で必要になる。"
  value       = google_kms_key_ring.main.name
}

# ============================================================
# CryptoKey
# ============================================================

output "crypto_key_ids" {
  description = "作成した CryptoKey の完全リソース ID。用途名で引ける。IAM バインディングの対象に使う。"
  value       = { for k, v in local.all_crypto_keys : k => v.id }
}

output "crypto_key_names" {
  description = "作成した CryptoKey の名前。用途名で引ける。"
  value       = { for k, v in local.all_crypto_keys : k => v.name }
}

# vault-unseal は crypto_keys の validation で必ず存在することが保証されている。
# 既存の呼び出し元との互換のため個別 output を残す。

output "vault_unseal_crypto_key_id" {
  description = "Vault auto-unseal 用 CryptoKey の完全リソース ID。IAM バインディングの対象に使う。"
  value       = local.all_crypto_keys["vault-unseal"].id
}

output "vault_unseal_crypto_key_name" {
  description = "Vault auto-unseal 用 CryptoKey 名。platform.unseal.config.crypto_key（契約①）経由で module.kubernetes_vault に渡す。"
  value       = local.all_crypto_keys["vault-unseal"].name
}
