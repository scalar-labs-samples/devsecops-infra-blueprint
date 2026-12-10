terraform {
  # ephemeral リソース: 1.10+、write-only 引数: 1.11+
  required_version = ">= 1.11"

  required_providers {
    google = {
      source = "hashicorp/google"
      # password_wo / password_wo_version（google_sql_user）と
      # secret_data_wo / secret_data_wo_version（google_secret_manager_secret_version）は
      # provider 6.23.0 で追加された。6.0〜6.22 では Unsupported argument になる。
      #
      # 下限 7.19 は root（global/gcp・test/infra・test/kubernetes）と版系列を揃えるため。
      # このモジュール単体が要る下限は 6.23。
      # 上限 < 8.0 は、8.0.0 の破壊的変更を読んでいないため（上げるときは別 issue で読む）。
      # 7.0 で google_sql_user は password_wo と password_wo_version の両方が必須になった。
      # main.tf は両方を書いている。
      version = ">= 7.19, < 8.0"
    }
    random = {
      source = "hashicorp/random"
      # ephemeral "random_password" は random 3.7.0 で追加された。
      version = ">= 3.7, < 4.0"
    }
  }
}
