terraform {
  required_version = ">= 1.11"

  required_providers {
    google = {
      source = "hashicorp/google"
      # 上限 < 8.0 は 8.0.0 の破壊的変更を読んでいないため（modules/gcp/audit-log-alerts と同じ）。
      version = ">= 7.19, < 8.0"
    }
  }
}
