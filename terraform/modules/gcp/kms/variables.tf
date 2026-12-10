# ============================================================
# 共通変数
# ============================================================

variable "project_id" {
  description = "GCP プロジェクト ID"
  type        = string
}

variable "region" {
  description = "GCP リージョン。KeyRing はリージョン単位で作成される。例: asia-northeast1"
  type        = string
}

variable "environment" {
  description = "環境名。test は削除保護なし（再作成可能であることが要件）、staging 以降は prevent_destroy = true が自動で掛かる。production は未解錠（実装計画 X-2 で全モジュール一括対応）。"
  type        = string

  validation {
    condition     = contains(["test", "staging"], var.environment)
    error_message = "environment は 'test' または 'staging' を指定してください。production は全モジュールの validation を一括で開ける作業（実装計画 X-2）で対応します。"
  }
}

# ============================================================
# 鍵の集合
# ============================================================

variable "crypto_keys" {
  description = <<-EOT
    作成する CryptoKey の集合。キーが鍵の用途名になり、実際の鍵名は
    "my-infra-<env>-key-<キー>" になる。

    既定は Vault の auto-unseal 用 1 本のみで、test 環境の従来動作と一致する。
    staging 以降は CMEK 用の鍵をここに追加する
    （test はデータ暗号化に Google 管理鍵を使うため unseal 鍵だけでよい）。

    rotation_period / destroy_scheduled_duration を省略すると、
    同名の変数（環境全体の既定値）が使われる。
  EOT

  type = map(object({
    rotation_period            = optional(string)
    destroy_scheduled_duration = optional(string)
    protection_level           = optional(string, "SOFTWARE")
  }))

  default = {
    "vault-unseal" = {}
  }

  validation {
    condition     = contains(keys(var.crypto_keys), "vault-unseal")
    error_message = "crypto_keys には 'vault-unseal' を必ず含めてください。Vault の auto-unseal はデータ暗号化の方針ではなく Vault が起動するための動作要件です。"
  }

  validation {
    condition = alltrue([
      for k, v in var.crypto_keys :
      contains(["SOFTWARE", "HSM"], v.protection_level)
    ])
    error_message = "protection_level は 'SOFTWARE' または 'HSM' を指定してください。"
  }

  validation {
    condition = alltrue([
      for k, v in var.crypto_keys :
      can(regex("^[a-z0-9-]+$", k))
    ])
    error_message = "crypto_keys のキーは英小文字・数字・ハイフンのみ使用できます（鍵名の一部になるため）。"
  }
}

# ============================================================
# CryptoKey 設定変数
# ============================================================

variable "rotation_period" {
  description = "CryptoKey の自動ローテーション周期の既定値。crypto_keys で鍵ごとに上書きできる。AWS KMS のデフォルト（365日）に合わせて 7776000s（90日）を推奨。最小 86400s（1日）。"
  type        = string
  default     = "7776000s" # 90 日

  validation {
    condition     = can(regex("^[0-9]+s$", var.rotation_period))
    error_message = "rotation_period は '86400s' のように秒数 + 's' の形式で指定してください。"
  }
}

variable "destroy_scheduled_duration" {
  description = "CryptoKeyVersion 破棄までの猶予期間の既定値。crypto_keys で鍵ごとに上書きできる。最小 86400s（24時間）・最大 10368000s（120日）。Test 環境は短め、本番相当は長め（デフォルト 2592000s = 30日）。"
  type        = string
  default     = "86400s" # 24 時間（Test 環境用最短値）

  validation {
    condition     = can(regex("^[0-9]+s$", var.destroy_scheduled_duration))
    error_message = "destroy_scheduled_duration は '86400s' のように秒数 + 's' の形式で指定してください。"
  }
}
