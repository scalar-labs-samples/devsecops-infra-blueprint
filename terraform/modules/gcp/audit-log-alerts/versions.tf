terraform {
  # ephemeral リソース: 1.10+、write-only 引数: 1.11+。呼び出す root は "= 1.14.8" で固定している。
  required_version = ">= 1.11"

  required_providers {
    google = {
      source = "hashicorp/google"
      # sensitive_labels.auth_token_wo / auth_token_wo_version（google_monitoring_notification_channel）は
      # provider 7.19.0 で追加された（7.18.0 までに無いことを確認し、root を 7.x に上げた）。
      # 上限 < 8.0 は 8.0.0 の破壊的変更を読んでいないため（modules/gcp/database と同じ）。
      version = ">= 7.19, < 8.0"
    }
  }
}
