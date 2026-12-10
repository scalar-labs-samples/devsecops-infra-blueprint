locals {
  name_prefix = "my-infra-${var.environment}"
  labels = {
    environment = var.environment
    managed_by  = "terraform"
    project     = "infra"
  }

  # 各鍵の設定にモジュール既定値を流し込む。
  # rotation_period / destroy_scheduled_duration は鍵ごとに上書きでき、
  # 省略時は変数の既定値（環境全体の方針）を使う。
  crypto_keys = {
    for name, cfg in var.crypto_keys : name => {
      rotation_period            = coalesce(cfg.rotation_period, var.rotation_period)
      destroy_scheduled_duration = coalesce(cfg.destroy_scheduled_duration, var.destroy_scheduled_duration)
      protection_level           = cfg.protection_level
    }
  }

  # prevent_destroy は変数・式を受け付けない（Terraform の制約で lifecycle ブロックは
  # リテラルのみ）。そのため「環境で保護の有無を切り替える」には同じ鍵を作る
  # リソースを 2 つ用意し、環境で振り分けるしかない。
  #
  # test          → 再作成可能であることが要件（使い捨て前提）なので prevent_destroy = false
  # staging 以降  → 鍵マテリアルを失うと復号できなくなるので prevent_destroy = true
  #
  # 片方は必ず空になるため、実際に作られる鍵は常に var.crypto_keys のとおり 1 セットである。
  is_ephemeral   = var.environment == "test"
  ephemeral_keys = local.is_ephemeral ? local.crypto_keys : {}
  protected_keys = local.is_ephemeral ? {} : local.crypto_keys

  # 出力用。2 つのリソースのどちらに入っていても同じキーで引けるようにする。
  all_crypto_keys = merge(google_kms_crypto_key.ephemeral, google_kms_crypto_key.protected)
}

# ============================================================
# KeyRing
# ============================================================
# GCP の KeyRing はリージョン単位の論理グループ。
# KeyRing 自体は削除不可（永続リソース）のため、terraform destroy しても残る。

resource "google_kms_key_ring" "main" {
  name     = "${local.name_prefix}-keyring"
  location = var.region
  project  = var.project_id
}

# ============================================================
# CryptoKey
# ============================================================
# CryptoKey 自体も削除不可（永続リソース）。実際に破棄されるのは CryptoKeyVersion（鍵マテリアル）。
# destroy_scheduled_duration: DESTROY_SCHEDULED 後の猶予期間（最短 24h・最長 120日）。
#
# 鍵の用途は var.crypto_keys で与える。既定は Vault の auto-unseal 用 1 本のみで、
# これは test 環境の従来動作と一致する。staging 以降は CMEK 用の鍵を足す
# （test はデータ暗号化に Google 管理鍵を使う）。
# unseal 鍵だけはデータ暗号化の方針ではなく Vault の動作要件のため test でも要る。

# test 用。再作成可能であることが要件のため削除保護を掛けない。
resource "google_kms_crypto_key" "ephemeral" {
  for_each = local.ephemeral_keys

  name            = "${local.name_prefix}-key-${each.key}"
  key_ring        = google_kms_key_ring.main.id
  rotation_period = each.value.rotation_period
  labels          = local.labels

  version_template {
    algorithm        = "GOOGLE_SYMMETRIC_ENCRYPTION"
    protection_level = each.value.protection_level
  }

  destroy_scheduled_duration = each.value.destroy_scheduled_duration

  lifecycle {
    prevent_destroy = false
  }
}

# staging 以降用。鍵マテリアルを失うと暗号化済みデータを復号できなくなるため削除保護を掛ける。
# terraform destroy を掛けても、この鍵がある限り root ごと destroy はできない（意図的）。
resource "google_kms_crypto_key" "protected" {
  for_each = local.protected_keys

  name            = "${local.name_prefix}-key-${each.key}"
  key_ring        = google_kms_key_ring.main.id
  rotation_period = each.value.rotation_period
  labels          = local.labels

  version_template {
    algorithm        = "GOOGLE_SYMMETRIC_ENCRYPTION"
    protection_level = each.value.protection_level
  }

  destroy_scheduled_duration = each.value.destroy_scheduled_duration

  lifecycle {
    prevent_destroy = true
  }
}

# ============================================================
# state 上のアドレス移動
# ============================================================
# 単一リソース google_kms_crypto_key.vault_unseal を for_each 化した。
# moved が無いと Terraform は「旧リソースを destroy して新リソースを create」と解釈し、
# CryptoKeyVersion（鍵マテリアル）が破棄予定になる。そうなると Vault が unseal できない。
#
# 鍵名は "${local.name_prefix}-key-vault-unseal" のままで変わらないため、
# moved 後の plan は No changes になる。

moved {
  from = google_kms_crypto_key.vault_unseal
  to   = google_kms_crypto_key.ephemeral["vault-unseal"]
}
