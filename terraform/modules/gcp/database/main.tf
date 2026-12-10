locals {
  name_prefix = "my-infra-${var.environment}"
  labels = {
    environment = var.environment
    managed_by  = "terraform"
    project     = "infra"
  }

  # database_version の接頭辞 => platform 契約の databases[*] に載せる engine / port。
  # 直接インデックスするため、未知の接頭辞は plan で Invalid index になる
  # （既定値に倒すと誤ったポートが apply を通り、接続失敗が実行時にしか出ない）。
  engine_by_version_prefix = {
    POSTGRES = { engine = "postgresql", port = 5432 }
    MYSQL    = { engine = "mysql", port = 3306 }
  }

  # Secret Manager IAM binding: インスタンス × リーダー の直積
  secret_reader_bindings = {
    for combo in flatten([
      for inst_key in keys(var.instances) : [
        for member in var.secret_readers : {
          key    = "${inst_key}/${member}"
          inst   = inst_key
          member = member
        }
      ]
    ]) : combo.key => combo
  }
}

# ============================================================
# Cloud SQL インスタンス
# ============================================================
# PSC（Private Service Connect）単独構成のため private_network は持たない
# （VPC ピアリングを使わないため module.network への依存が無い）。
# allowed_consumer_projects は自プロジェクトのみ許可し、コンシューマ側のリソース
# （modules/gcp/network の google_compute_address / google_compute_forwarding_rule）は
# 呼び出し元経由で psc_service_attachment_link output を受け取って作る。
# availability_type: ZONAL（シングル AZ）または REGIONAL（HA）。
# deletion_protection_enabled: インスタンスレベルの削除保護。Staging は必ず true にすること。
# CMEK: encryption_key_name が空の場合は Google マネージドキーを使用。
# encryption_key_name の変更はインスタンスの置き換えを伴い、同名衝突で失敗する
# （create_before_destroy の伝播。未解消。google_secret_manager_secret_version
# の lifecycle 直上のコメント (2)(3) と README を参照）。

resource "google_sql_database_instance" "main" {
  for_each = var.instances

  name             = "${local.name_prefix}-${each.key}"
  database_version = var.database_version
  region           = var.region
  project          = var.project_id

  encryption_key_name = var.encryption_key_name != "" ? var.encryption_key_name : null

  deletion_protection = var.deletion_protection

  settings {
    tier              = each.value.tier
    availability_type = each.value.availability_type
    disk_size         = each.value.disk_size
    disk_type         = each.value.disk_type
    disk_autoresize   = var.disk_autoresize

    user_labels = local.labels

    ip_configuration {
      ipv4_enabled = false

      psc_config {
        psc_enabled               = true
        allowed_consumer_projects = [var.project_id]
      }

      # ssl_mode: ENCRYPTED_ONLY で全接続に SSL 必須（enable_ssl_enforcement = true の場合）
      # ALLOW_UNENCRYPTED_AND_ENCRYPTED: SSL 任意（Test 環境デフォルト）
      ssl_mode = var.enable_ssl_enforcement ? "ENCRYPTED_ONLY" : "ALLOW_UNENCRYPTED_AND_ENCRYPTED"
    }

    backup_configuration {
      enabled    = true
      start_time = var.backup_start_time
      # transaction_log_retention_days: PITR 用ログ保持日数（1〜7）。backup_retention_days とは別設定。
      point_in_time_recovery_enabled = var.enable_point_in_time_recovery
      transaction_log_retention_days = min(var.backup_retention_days, 7)
      backup_retention_settings {
        # retained_backups はバックアップ「回数」であり「日数」ではない（1 日 1 回実行の場合は日数と一致）。
        retained_backups = var.backup_retention_days
      }
    }

    maintenance_window {
      day          = var.maintenance_window_day
      hour         = var.maintenance_window_hour
      update_track = "stable"
    }

    database_flags {
      name  = "max_connections"
      value = tostring(var.max_connections)
    }

    insights_config {
      query_insights_enabled = var.enable_query_insights
    }
  }

  lifecycle {
    # Test 環境は deletion_protection = false（使い捨て）。
    # Staging 以降は deletion_protection = true を指定すること。
    prevent_destroy = false
  }
}

# ============================================================
# Database
# ============================================================

resource "google_sql_database" "main" {
  for_each = var.instances

  name     = var.database_name
  instance = google_sql_database_instance.main[each.key].name
  project  = var.project_id
}

# ============================================================
# DB パスワード生成（ephemeral: state/plan に残らない）
# ============================================================
# ephemeral "random_password" は apply のたびに再生成されるが、
# password_wo_version を変えない限り Cloud SQL / Secret Manager には送信されない。
# ローテーションは var.master_password_versions のインクリメントで制御する。
# special = false: JDBC URL で + がスペースに変換される問題（Analytics DB で実際に踏んだ）を回避する。

ephemeral "random_password" "db_master" {
  for_each = var.instances

  length  = 32
  special = false
}

# ============================================================
# User
# ============================================================

resource "google_sql_user" "main" {
  for_each = var.instances

  name                = var.master_username
  instance            = google_sql_database_instance.main[each.key].name
  password_wo         = ephemeral.random_password.db_master[each.key].result
  password_wo_version = lookup(var.master_password_versions, each.key, 1)
  project             = var.project_id
  # ABANDON: ユーザーがオブジェクトを所有している場合でも terraform destroy でエラーにならない。
  # DROP に変更すると依存オブジェクトが残っている際に destroy が失敗するため ABANDON を維持すること。
  deletion_policy = "ABANDON"
}

# ============================================================
# Secret Manager（管理者パスワードの保管）
# ============================================================
# 保管対象: Cloud SQL 組み込み管理者ユーザー（var.master_username）のパスワード。
# 用途: IAM 認証移行後も GRANT 実行・障害時の直接接続に使う管理者用途のみ。
#       アプリ（ScalarDB）への自動配布の IAM 認証で不要になる（C-2 決定済み）。
# secret_data_wo: write-only 属性であり state/plan にパスワードが入らない。
# secret_data_wo_version: password_wo_version と揃えることで同一タイミングでローテーションする。

resource "google_secret_manager_secret" "db_master" {
  for_each = var.instances

  secret_id = "${local.name_prefix}-${each.key}-master-password"
  project   = var.project_id
  labels    = local.labels

  replication {
    auto {}
    # customer_managed_encryption 未指定（Google 管理鍵を使用）。
    # Test 環境はコスト・複雑度優先のため CMEK を適用しない意図的な判断
    # （modules/gcp/gitlab-runner の Runner トークン Secret と同じ扱い）。
    # Staging では module.kms の既存キーを参照して customer_managed_encryption を追加すること。
    # replication は ForceNew のため、後から CMEK を足すと Secret ごと再作成され
    # 全バージョンが失われる。Staging は新規作成時に決めること。
  }
}

resource "google_secret_manager_secret_version" "db_master" {
  for_each = var.instances

  secret                 = google_secret_manager_secret.db_master[each.key].id
  secret_data_wo         = ephemeral.random_password.db_master[each.key].result
  secret_data_wo_version = lookup(var.master_password_versions, each.key, 1)
  # DISABLE: 削除ではなく無効化する。バージョンを消すと過去の値が回復不能になる一方、
  # ローテーション後の旧バージョンを enabled で残すと古いパスワードが読める状態が続くため。
  # 無効化されたバージョンは gcloud secrets versions enable で戻せる。
  deletion_policy = "DISABLE"
  # google_sql_user を先に適用する（順序の固定のみで同時成功は保証しない）。Secret 側だけ
  # 失敗したら master_password_versions をもう一段上げて両方を書き直すこと。

  # secret_data_wo_version は ForceNew のため置き換えになる。destroy-then-create だと
  # 有効な値が読めない窓ができるため create_before_destroy にしている。
  # この create_before_destroy は google_sql_database_instance.main まで伝播する:
  # (1) 以前は module 単位 depends_on 経由で module.network 全体に伝播し Error: Cycle に
  #     なっていた。Cloud SQL を PSC 単独構成にし
  #     private_network 自体を持たなくしたことで、module.network への依存が無くなり、
  #     この伝播経路自体が無くなった。
  # (2)(3) インスタンス置き換え時の同名衝突と Secret Manager の乖離は未解消（README 参照）。
  #     PSA/PSC どちらでも変わらない、CBD 自体に起因する問題。
  lifecycle {
    create_before_destroy = true
  }

  depends_on = [google_sql_user.main]
}

# ============================================================
# Secret Manager IAM（管理者パスワード読み取り権限）
# ============================================================
# var.secret_readers に列挙したメンバーに roles/secretmanager.secretAccessor を付与する。
# gcp/test は誰にも渡していない。apply SA は中身を読まない: db_master の版は secret_data_wo_version を持ち、
# provider（lockfile の v7.46.2）は :access を呼ばない。refresh は実測済み。作成直後の読み取りは provider の
# ソースを読んだだけで未実測。provider を上げるときは再確認する（versions.tf の制約は >= 7.19, < 8.0）。
# 人間は roles/owner 経由で全 Secret を読める（意図した経路ではないため の続きで整理する）。
# 読み手を足せば差分に出るが、apply SA は自分に付け直せるため（global/gcp の ci_apply_permissions）、
# 防げるのは意図しない読み取りまで。
# 踏み台 VM の SA は versions.access を持たず読めない（PERMISSION_DENIED を実測。専用 SA へ移した後も
# 付与は roles/container.developer のみ）。踏み台を緊急時経路にするなら、ここに足す。
# アプリ（ScalarDB）の IAM 認証を使うため Secret Manager を参照しない（C-2 決定済み）。

resource "google_secret_manager_secret_iam_member" "db_master_reader" {
  for_each = local.secret_reader_bindings

  secret_id = google_secret_manager_secret.db_master[each.value.inst].id
  role      = "roles/secretmanager.secretAccessor"
  member    = each.value.member
  project   = var.project_id
}
