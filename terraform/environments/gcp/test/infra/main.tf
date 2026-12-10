locals {
  environment = "test"

  # global/gcp が account_id = "infra-terraform-apply" 固定で project_id 内に作る SA。
  # 変数で受けると project_id と食い違ったときに別環境の SA へ actAs を渡してしまう。
  # 同じ導出は scripts/setup-gcp-test/lib/config.sh も持つ。改名時は両方を同時に直すこと
  # （setup-gcp-test.sh の assert_ci_sa_identity_matches が全ステップの手前で照合する）。
  # kubernetes root は下の output 経由でこの SA を読むため、写しを持たない。
  ci_apply_sa_email = "infra-terraform-apply@${var.project_id}.iam.gserviceaccount.com"
  # 全ブランチから impersonate できる MR 用 plan SA。Vault の
  # bound_service_accounts からは外した（下の ci_plan_refresh_sa_email に置き換え済み）。
  # ここに残すのは assert_ci_sa_identity_matches（scripts/setup-gcp-test/lib/common.sh）が
  # global/gcp の account_id との一致を照合する対象として読むため（この SA 自体は
  # .gcp_terraform_base の既定 SA として引き続き使われている）。
  ci_plan_sa_email = "infra-terraform-plan@${var.project_id}.iam.gserviceaccount.com"
  # main ブランチのみ impersonate 可能な plan(refresh) SA
  # （global/gcp の google_service_account_iam_member.ci_plan_refresh_wif）。
  # Vault の GCP auth method（module.gcp_vault_auth、module.vault の cloud_auth.gcp から分割）の
  # read-only role が bound_service_accounts に使う（下の output 参照）。
  ci_plan_refresh_sa_email = "infra-terraform-plan-refresh@${var.project_id}.iam.gserviceaccount.com"

  required_apis = [
    "compute.googleapis.com",
    "cloudkms.googleapis.com",
    "sqladmin.googleapis.com",
    "container.googleapis.com",
    "secretmanager.googleapis.com",
    "dataproc.googleapis.com",
    # Workload Identity 用 SA（google_service_account / _iam_member）
    "iam.googleapis.com",
    # google_project_iam_member（Dataproc worker ロール等）
    "cloudresourcemanager.googleapis.com",
    # 踏み台への IAP TCP 転送。google_iap_tunnel_instance_iam_binding が
    # 許可を書くだけで、実際にトンネルを張る時点でこの API が要る。
    "iap.googleapis.com",
    # Kong 公開ドメインの権威ゾーン（dns.tf）
    "dns.googleapis.com",
    # フローログ用の Cloud Logging バケットと Sink（flow-logs.tf）
    "logging.googleapis.com",
    # Alloy が Kong のアクセスログを OTLP で Cloud Logging に書く受け口（kong-access-logs.tf）
    "telemetry.googleapis.com",
    # 監査ログのログベースアラートと Slack の通知チャネル（audit-log-alerts.tf）
    "monitoring.googleapis.com",
    # データアクセスログで記録を取るサービス（audit-logging.tf）。どちらも既定で有効になるが、記録の
    # 元になるので確実に有効にする側へ宣言する（storage は audit config を書く対象。iamcredentials は audit config
    # では iam に含まれ、記録だけがこの名前で残る。この一覧は apply-infra の ensure_apis_enabled が有効化する。
    # enable-apis は読まず、固定の BOOTSTRAP_APIS だけを有効にする）。
    "iamcredentials.googleapis.com",
    "storage.googleapis.com",
    # SCC のサービスの有効化状態を gcloud scc manage で照会する。Terraform に有効化のリソースは無く、
    # 手作業で有効にしていた API を宣言に足す。
    "securitycentermanagement.googleapis.com",
  ]
}

# ============================================================
# API 有効化
# ============================================================
# network モジュールが依存する API を明示的に有効化する。
# disable_on_destroy = false: API 無効化はデータ消失リスクがあるため行わない。

resource "google_project_service" "required" {
  for_each = toset(local.required_apis)

  project            = var.project_id
  service            = each.value
  disable_on_destroy = false
}

# ============================================================
# CI apply SA の存在確認
# ============================================================
# local.ci_apply_sa_email は project_id からの組み立てなので、その project へ
# global/gcp を apply し忘れると、存在しない SA へ actAs を渡すバインディングになる。
# assert_ci_sa_identity_matches は名前と project の食い違いしか見ないため、
# 「名前は正しいが SA がまだ無い」はここでしか捕まらない。
#
# members からは参照しない。data は参照の有無に関わらず plan で読まれるため
# 存在確認としては同じに効き、for_each のキー（member 文字列）を静的に保てる。
# 消さないこと。この1ブロックが、SA が実在するという前提が破れたことを plan で気づく唯一の経路。
#
# depends_on は付けない。data source に付けると依存先に保留中の変更があるとき
# 読み取りが apply まで遅延し、plan で止まらなくなる。SA を作る global/gcp 側が
# iam.googleapis.com を先に有効化しているため、この root に来る時点で API は有効。
# project は指定しない。account_id がメール形式のとき provider は projects/- で引くため
# 引数として渡しても解決には使われない。project の一致はメールアドレス自体が担保する。
# 存在確認だけが目的で参照は不要（上記コメント参照）。tflint の unused declarations 検出を抑止する。
# tflint-ignore: terraform_unused_declarations
data "google_service_account" "ci_apply" {
  account_id = local.ci_apply_sa_email
}

# ============================================================
# Network
# ============================================================

module "network" {
  source = "../../../../modules/gcp/network"

  project_id          = var.project_id
  region              = var.region
  environment         = local.environment
  private_subnet_cidr = var.network.private_subnet_cidr
  data_subnet_cidr    = var.network.data_subnet_cidr
  gke_pods_cidr       = var.network.gke_pods_cidr
  gke_services_cidr   = var.network.gke_services_cidr
  iap_members         = var.iap_members

  bastion_resource_policies = local.instance_schedule_policies

  # VPC Flow Logs → flow-logs.tf の Log Sink で 90 日のバケットへ。
  # 集約間隔は AWS の max_aggregation_interval（modules/aws/network で 600 秒を明示）に合わせる。集約は同じ接続の
  # パケットを 1 レコードにまとめるだけで、フローは落ちない。サンプリング 1.0 は AWS の
  # traffic_type = ALL に対応する（GCP は 1.0 でも一次サンプリングがあり、全接続は保証されない）。
  enable_vpc_flow_logs           = true
  flow_logs_aggregation_interval = "INTERVAL_10_MIN"
  flow_logs_sampling             = 1.0

  # Cloud SQL は PSC 単独構成。コンシューマ側リソース
  # （google_compute_address / google_compute_forwarding_rule）を network モジュールに
  # 作らせるため、database モジュールの output を渡す。依存の向きは
  # network → database の一方向で、database は network を一切参照しない。
  # キーは var から作る。output をそのまま渡すと、state に無いインスタンスの map が
  # キーごと未確定になり、更地での terraform import（apply-infra の KMS）が
  # for_each で落ちる（実測。plan は通るので CI では気づけない）。
  psc_consumer_endpoints = { for k in keys(var.database.instances) : k => module.database.psc_service_attachment_link[k] }

  instance_creator_members = ["serviceAccount:${local.ci_apply_sa_email}"]

  depends_on = [google_project_service.required]
}

# ============================================================
# Storage
# ============================================================

module "storage" {
  source = "../../../../modules/gcp/storage"

  project_id  = var.project_id
  region      = var.region
  environment = local.environment

  analytics_metering_lifecycle_days = var.storage.analytics_metering_lifecycle_days
  # GSA のメールアドレスは作成前は未確定で for_each の集合に使えないため、付けるかどうかは workload_identities のキーで判定する。
  analytics_metering_writer_enabled        = contains(keys(var.workload_identities), "scalardb_analytics")
  analytics_metering_service_account_email = try(module.kubernetes_cluster.workload_identity_emails["scalardb_analytics"], null)

  # GCS の vpc_flow_logs バケットは使わない。フローログは Cloud Logging の 90 日バケットへ
  # flow-logs.tf の Log Sink で集める（全環境 90 日の方針に合わせ、保存先を Cloud Logging の 1 か所にするため）。
  # audit_logs はデータアクセスログの送り先（audit-logging.tf の Log Sink）
  enable_vpc_flow_logs_bucket = false
  enable_audit_logs_bucket    = true

  enable_velero_bucket         = var.storage.enable_velero_bucket
  velero_backup_retention_days = var.storage.velero_backup_retention_days
  # velero をやめるときに tfvars だけで戻せるようにする（enable_velero_bucket = false +
  # workload_identities.velero の削除）。true のまま GSA が無ければ modules/gcp/storage の
  # validation で落ちる。
  velero_service_account_email = try(module.kubernetes_cluster.workload_identity_emails["velero"], null)

  # loki / tempo は Staging 環境のみ有効化
  enable_loki_bucket  = false
  enable_tempo_bucket = false
}

# ============================================================
# KMS
# ============================================================

module "kms" {
  source = "../../../../modules/gcp/kms"

  project_id                 = var.project_id
  region                     = var.region
  environment                = local.environment
  rotation_period            = var.kms.rotation_period
  destroy_scheduled_duration = var.kms.destroy_scheduled_duration

  depends_on = [google_project_service.required]
}

# ============================================================
# Kubernetes Cluster
# ============================================================

module "kubernetes_cluster" {
  source = "../../../../modules/gcp/kubernetes-cluster"

  project_id  = var.project_id
  region      = var.region
  environment = local.environment

  network    = module.network.network_self_link
  subnetwork = module.network.private_subnet_self_link

  kubernetes_version            = var.kubernetes_cluster.kubernetes_version
  system_node_count             = var.kubernetes_cluster.system_node_count
  system_machine_type           = var.kubernetes_cluster.system_machine_type
  system_node_locations         = var.kubernetes_cluster.system_node_locations
  deletion_protection           = var.kubernetes_cluster.deletion_protection
  pods_secondary_range_name     = module.network.gke_pods_range_name
  services_secondary_range_name = module.network.gke_services_range_name

  enable_private_nodes            = var.kubernetes_cluster.enable_private_nodes
  master_ipv4_cidr_block          = var.kubernetes_cluster.master_ipv4_cidr_block
  gcp_public_cidrs_access_enabled = var.kubernetes_cluster.gcp_public_cidrs_access_enabled
  enable_vertical_pod_autoscaling = var.kubernetes_cluster.enable_vertical_pod_autoscaling

  # NAT 出口 IP は apply して初めて確定するため tfvars に書かない。
  # module.network の output から組み立てることで、実体（GCP 側の IP）と
  # 許可リストの値が常に一致する状態を保つ。
  master_authorized_networks = concat(
    var.master_authorized_networks,
    [{
      cidr_block   = "${module.network.nat_external_ip}/32"
      display_name = "cloud-nat-egress"
    }]
  )

  node_groups         = var.node_groups
  workload_identities = var.workload_identities

  # ノード SA はモジュールが作る専用 SA。CI apply SA にその actAs を渡す
  # （渡し忘れると plan は通り apply だけが権限エラーで落ちる。terraform/README.md 参照）。
  instance_creator_members = ["serviceAccount:${local.ci_apply_sa_email}"]

  depends_on = [google_project_service.required]
}

# Vault の auto-unseal 鍵の使用権限。プロジェクト全体スコープで
# roles/cloudkms.cryptoKeyEncrypterDecrypter を付けると全ての鍵を使えてしまうため、
# workload_identities.vault.roles は空にして鍵1本に絞る。
resource "google_kms_crypto_key_iam_member" "vault_unseal" {
  crypto_key_id = module.kms.vault_unseal_crypto_key_id
  role          = "roles/cloudkms.cryptoKeyEncrypterDecrypter"
  member        = "serviceAccount:${module.kubernetes_cluster.workload_identity_emails["vault"]}"
}

# Vault の gcpckms seal は起動時に GetCryptoKey で鍵の存在確認を行うが、
# cloudkms.cryptoKeys.get は cryptoKeyEncrypterDecrypter に含まれない
# （gcloud iam roles describe roles/cloudkms.cryptoKeyEncrypterDecrypter で実測。
# useToEncrypt/useToDecrypt/locations.get,list/resourcemanager.projects.get のみ）。
# roles/cloudkms.viewer は cryptoKeyVersions.get,list 等も含む束になるため、
# 必要な1権限だけのカスタムロールを同じ鍵1本にだけ束ねる。
resource "google_project_iam_custom_role" "vault_unseal_key_getter" {
  role_id     = "infraVaultUnsealKeyGetter"
  title       = "Vault auto-unseal: read the KMS key (GetCryptoKey only)"
  description = "Vault gcpckms seal の起動時 GetCryptoKey 用。cryptoKeys.get のみ。"
  permissions = ["cloudkms.cryptoKeys.get"]

  # global/gcp のカスタムロールと同じ理由: 削除後 44 日間 role_id が予約され、同じ ID では作り直せない。
  lifecycle {
    prevent_destroy = true
  }
}

resource "google_kms_crypto_key_iam_member" "vault_unseal_getter" {
  crypto_key_id = module.kms.vault_unseal_crypto_key_id
  role          = google_project_iam_custom_role.vault_unseal_key_getter.id
  member        = "serviceAccount:${module.kubernetes_cluster.workload_identity_emails["vault"]}"
}

# velero backup describe / logs 等の CLI は Velero が発行する署名付き URL でバケットを読む。
# 署名は自 GSA への signBlob で行うため自己バインドが要る（velero-plugin-for-gcp README）。
resource "google_service_account_iam_member" "velero_sign_blob" {
  count = var.storage.enable_velero_bucket ? 1 : 0

  service_account_id = "projects/${var.project_id}/serviceAccounts/${module.kubernetes_cluster.workload_identity_emails["velero"]}"
  role               = "roles/iam.serviceAccountTokenCreator"
  member             = "serviceAccount:${module.kubernetes_cluster.workload_identity_emails["velero"]}"
}

# ============================================================
# Vault GCP Auth Method 用 IAM
# ============================================================
# 消すと module.vault（gcp/test/kubernetes）の GCP auth が成立しない。Vault 側は対象 SA の
# 公開鍵を引けなくなり、クライアント側は自 SA への signJwt を呼べなくなる。
#
# bastion の email は Computed。set にすると更地からの apply で for_each のキーが未確定になり
# plan ごと落ちるため、キーは静的にして email は値側に置く。
locals {
  # 全ブランチ可の ci_plan ではなく main 限定の ci_plan_refresh を bind する。
  # module.vault 側（terraform/modules/vault）も同時に read-only role（gitlab_ci_plan）へ
  # 切り替えているため、この2つは同じ MR で揃える必要がある（片方だけ変えると
  # Vault 側が期待する SA の公開鍵を読めなくなり login が壊れる）。
  vault_gcp_auth_bound_service_accounts = {
    ci_plan_refresh = local.ci_plan_refresh_sa_email
    ci_apply        = local.ci_apply_sa_email
    bastion         = module.network.bastion_service_account_email
  }
}

# プロジェクト全体スコープ（securityReviewer 等）にしない。SA リソース単位で絞る。
resource "google_service_account_iam_member" "vault_gcp_auth_reader" {
  for_each = local.vault_gcp_auth_bound_service_accounts

  service_account_id = "projects/${var.project_id}/serviceAccounts/${each.value}"
  role               = "roles/iam.serviceAccountViewer"
  member             = "serviceAccount:${module.kubernetes_cluster.workload_identity_emails["vault"]}"
}

# 自己バインド。auth_login_gcp（type=iam）が自 SA に signJwt を打つため。
resource "google_service_account_iam_member" "vault_gcp_auth_token_creator" {
  for_each = local.vault_gcp_auth_bound_service_accounts

  service_account_id = "projects/${var.project_id}/serviceAccounts/${each.value}"
  role               = "roles/iam.serviceAccountTokenCreator"
  member             = "serviceAccount:${each.value}"
}

# ============================================================
# GitLab Runner
# ============================================================

module "gitlab_runner" {
  source = "../../../../modules/gcp/gitlab-runner"

  project_id  = var.project_id
  environment = local.environment

  network    = module.network.network_self_link
  subnetwork = module.network.private_subnet_self_link

  machine_type           = var.gitlab_runner.machine_type
  zone                   = var.gitlab_runner.zone
  gitlab_runner_version  = var.gitlab_runner.gitlab_runner_version
  runner_token_secret_id = var.gitlab_runner.runner_token_secret_id
  concurrent_jobs        = var.gitlab_runner.concurrent_jobs

  extra_runner_token_secret_ids = [for r in var.gitlab_runner.extra_runners : r.token_store]

  resource_policies = local.instance_schedule_policies

  instance_creator_members = ["serviceAccount:${local.ci_apply_sa_email}"]

  depends_on = [google_project_service.required]
}

# ============================================================
# Database
# ============================================================

module "database" {
  source = "../../../../modules/gcp/database"

  project_id               = var.project_id
  region                   = var.region
  environment              = local.environment
  master_password_versions = var.database_master_password_versions
  instances                = var.database.instances
  backup_start_time        = var.database.backup_start_time
  # null ならモジュールの既定（nullable = false）
  maintenance_window_day  = var.database.maintenance_window_day
  maintenance_window_hour = var.database.maintenance_window_hour
  # 管理者パスワードの読み手の受け口。今は誰にも渡さない。apply SA が中身を読まない根拠は
  # modules/gcp/database/main.tf。更地の setup で versions.access の 403 が出たら、この空の付与を疑う。
  # 人間は roles/owner で読む（create-db-roles.sh）。アプリ（ScalarDB）は、別の作業で入れる IAM 認証で Secret Manager を使わない。
  secret_readers = []
  # Test 環境は Google 管理鍵を使う（Staging は CMEK）。Staging では module.kms に Cloud SQL 用の
  # CryptoKey を追加し encryption_key_name を渡すこと。staging を新規作成する際に
  # 最初から指定する分は問題ない。既存インスタンスへの後付けはインスタンスの再作成を伴い、
  # モジュール内の create_before_destroy が伝播して同名衝突で失敗する
  # （apply を分けても回避できない。PSA/PSC どちらでも変わらない）。

  # module.network は一切参照しない。PSC 単独構成のため
  # Cloud SQL インスタンスの作成は VPC ピアリングの完了を待つ必要が無く、
  # module 単位・値参照どちらの依存も不要。コンシューマ側の配線は
  # module "network" 側が本モジュールの psc_service_attachment_link を
  # 受け取って行う（依存の向きが逆転している点に注意）。
  # ただし sqladmin / secretmanager API の有効化には依存する（旧コードは
  # depends_on = [module.network] 経由で間接的に待っていた）。既存 test は
  # API 有効済みのため検出できないが、GCP staging root 新設時は必須。
  # google_project_service は module.network を参照しないため、この
  # depends_on を足しても create_before_destroy の伝播経路は復活しない。
  depends_on = [google_project_service.required]
}

# ============================================================
# Dataproc
# ============================================================

module "dataproc" {
  source = "../../../../modules/gcp/dataproc"

  project_id  = var.project_id
  region      = var.region
  environment = local.environment
  network     = module.network.network_self_link
  subnetwork  = module.network.private_subnet_self_link

  enabled                  = var.dataproc.enabled
  idle_delete_ttl          = var.dataproc.idle_delete_ttl
  master_machine_type      = var.dataproc.master_machine_type
  worker_machine_type      = var.dataproc.worker_machine_type
  worker_count             = var.dataproc.worker_count
  preemptible_worker_count = var.dataproc.preemptible_worker_count
  image_version            = var.dataproc.image_version
  log_expiration_days      = var.dataproc.log_expiration_days

  # analytics_spark_connector_version / analytics_server_host は override_properties（ForceNew）に
  # 使う。IP は scalardb-analytics.tf で先に予約するため、apply 1 回で渡せる。
  analytics_spark_connector_version = var.dataproc.analytics_spark_connector_version
  analytics_server_host             = var.scalardb_analytics_enabled ? google_compute_address.scalardb_analytics_server[0].address : ""

  cluster_creator_members = ["serviceAccount:${local.ci_apply_sa_email}"]

  depends_on = [google_project_service.required, module.network]
}
