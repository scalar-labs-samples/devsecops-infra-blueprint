terraform {
  required_version = "= 1.14.8"

  required_providers {
    google = {
      source  = "hashicorp/google"
      version = "= 7.46.2"
    }
    # IAM 伝播待ち（modules/gcp/dataproc・kubernetes-cluster・gitlab-runner・network の time_sleep）
    time = {
      source  = "hashicorp/time"
      version = "= 0.14.1"
    }
    # ephemeral "random_password" で Cloud SQL 管理者パスワードを生成する。
    # 3.7.0+ で ephemeral リソースが追加された。
    random = {
      source  = "hashicorp/random"
      version = "= 3.7.2"
    }
  }
}
