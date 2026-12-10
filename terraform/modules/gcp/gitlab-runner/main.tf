locals {
  name_prefix = "my-infra-${var.environment}"
  # startup-script のエラーメッセージが stop / start コマンドを案内するため、
  # VM 名は resource とテンプレートの両方から同じ値を参照する。
  instance_name = "${local.name_prefix}-gitlab-runner"
  # scripts/setup-gcp-test/lib/config.sh の RUNNER_TOKEN_SECRET_ID が同じ規約を持つ
  # （bootstrap は apply 前に名前が要るので output からは取れない）。
  # 両者がずれていないことは setup-gcp-test.spec.sh の「名前の真実源」の節が照合する。
  derived_runner_token_secret_id = "${local.name_prefix}-gitlab-runner-token"
  runner_token_secret_id         = var.runner_token_secret_id != "" ? var.runner_token_secret_id : local.derived_runner_token_secret_id
  labels = {
    environment = var.environment
    managed_by  = "terraform"
    project     = "infra"
  }

  # 按分せずに全 Runner が concurrent_jobs をそのまま上限にすると、
  # 1プロジェクトのバーストが他プロジェクトのジョブを待たせる（AWS 版と同じ）。
  # --limit 0 は config.toml からキーごと消えて無制限になるため、下限を 1 にする。
  runner_count = 1 + length(var.extra_runner_token_secret_ids)
  runner_limit = max(1, floor(var.concurrent_jobs / local.runner_count))

  # known_environments は静的集合なので、environment が test/staging でも
  # production の account_id 超過を plan 時に検出できる。
  known_environments = toset(concat(["test", "staging", "production"], [var.environment]))
  name_prefixes      = { for env in local.known_environments : env => "my-infra-${env}" }

  # production は "-runner-sa" だと 31 文字で上限超過。default を縮めると
  # test/staging の既存 GSA が置き換わるため、production だけ上書きで縮める。
  runner_sa_account_id_suffix_overrides = {
    production = "-runner"
  }
  runner_sa_account_ids = {
    for env in local.known_environments : env =>
    "${local.name_prefixes[env]}${lookup(local.runner_sa_account_id_suffix_overrides, env, "-runner-sa")}"
  }
  runner_sa_account_id = local.runner_sa_account_ids[var.environment]

  # 検査の判定式は precondition と error_message の両方から引くため local に出す。
  runner_sa_account_id_violations = [
    for env, name in local.runner_sa_account_ids :
    "${env} → \"${name}\"（${length(name)} 文字）"
    if !(can(regex("^[a-z][-a-z0-9]*[a-z0-9]$", name)) && length(name) >= 6 && length(name) <= 30)
  ]
}

# ============================================================
# Service Account
# ============================================================
# Runner VM に付与する SA。AWS の IAM Instance Profile 相当。
# Secret Manager からトークンを取得する権限のみ付与する最小権限構成。
# Terraform 操作（GCP API）は GitLab WIF → SA Impersonation で完結するため追加権限不要。

resource "google_service_account" "gitlab_runner" {
  account_id   = local.runner_sa_account_id
  display_name = "GitLab Runner SA (${var.environment})"
  project      = var.project_id

  # "-runner-sa" のままだと production で apply が GCP API に弾かれる（plan は通る）。
  lifecycle {
    precondition {
      condition     = length(local.runner_sa_account_id_violations) == 0
      error_message = "GitLab Runner SA の account_id が GCP の規約（6〜30 文字、英小文字始まり、英数字とハイフンのみ）を満たさない環境があります: ${join("、", local.runner_sa_account_id_violations)}。main.tf の runner_sa_account_id_suffix_overrides にその環境ぶんの短い suffix を追加してください。default（\"-runner-sa\"）を変えると全環境の GSA 名が変わり既存が置き換わります。"
    }
  }
}

resource "google_secret_manager_secret_iam_member" "runner_token_accessor" {
  project   = var.project_id
  secret_id = google_secret_manager_secret.runner_token.secret_id
  role      = "roles/secretmanager.secretAccessor"
  member    = "serviceAccount:${google_service_account.gitlab_runner.email}"
}

resource "google_secret_manager_secret_iam_member" "extra_runner_token_accessor" {
  for_each = google_secret_manager_secret.extra_runner_token

  project   = var.project_id
  secret_id = each.value.secret_id
  role      = "roles/secretmanager.secretAccessor"
  member    = "serviceAccount:${google_service_account.gitlab_runner.email}"
}

# VM に専用 SA をアタッチするため、VM を作成するプリンシパルに actAs が必要。
resource "google_service_account_iam_member" "runner_sa_user" {
  for_each = toset(var.instance_creator_members)

  service_account_id = google_service_account.gitlab_runner.name
  role               = "roles/iam.serviceAccountUser"
  member             = each.value
}

# VM 作成時に actAs が検査されるが、付与直後は伝播前で通らない。CI の apply ジョブは
# 再試行しないため作成時のみ待つ（根拠と限界は modules/gcp/dataproc の同名リソース）。
resource "time_sleep" "runner_sa_user" {
  create_duration = "120s"

  triggers = {
    service_account = google_service_account.gitlab_runner.email
    creators        = join(",", sort(var.instance_creator_members))
  }

  depends_on = [google_service_account_iam_member.runner_sa_user]
}

# ============================================================
# Secret Manager（Runner トークン）
# ============================================================
# AWS SSM Parameter Store（SecureString）相当。
# Secret コンテナのみ Terraform で管理し、バージョン（実トークン）は構築スクリプト
# （setup-gcp-test.sh bootstrap-runner-token）が GitLab API で Runner を作って登録する。
# 手で入れ直すときは、Secret に version を追加して VM を stop / start する。
# extra_runner_token_secret_ids に列挙した Secret も同じ。

resource "google_secret_manager_secret" "runner_token" {
  secret_id = local.runner_token_secret_id
  project   = var.project_id

  replication {
    auto {}
    # customer_managed_encryption 未指定（Google 管理鍵を使用）。
    # AWS 版は専用 CMK を作成して kms:Decrypt を限定しているが、
    # Test 環境はコスト・複雑度優先のため CMEK を適用しない意図的な判断。
    # Staging では module.kms の既存キーを参照して customer_managed_encryption を追加すること。
  }

  labels = local.labels
}

# 相乗りさせる Runner のトークン置き場。primary と同じ形（Google 管理鍵・auto replication）で作る。
resource "google_secret_manager_secret" "extra_runner_token" {
  for_each = toset(var.extra_runner_token_secret_ids)

  secret_id = each.value
  project   = var.project_id

  replication {
    auto {}
  }

  labels = local.labels
}

# ============================================================
# Firewall Rules（egress）
# ============================================================
# GCP はデフォルトで egress 全許可のため、AWS SG 相当の最小権限に絞る。
# Runner が必要な送信先: GitLab.com・Docker Hub・GCP API（443）・パッケージリポジトリ（80）
# Vault へは kubectl port-forward（GKE API の 443）で届くため個別の許可は不要

resource "google_compute_firewall" "runner_egress_https" {
  name      = "${local.name_prefix}-fw-runner-egress-https"
  network   = var.network
  project   = var.project_id
  direction = "EGRESS"
  priority  = 100

  allow {
    protocol = "tcp"
    ports    = ["443"]
  }

  destination_ranges = ["0.0.0.0/0"]
  target_tags        = ["gitlab-runner"]
}

resource "google_compute_firewall" "runner_egress_http" {
  name      = "${local.name_prefix}-fw-runner-egress-http"
  network   = var.network
  project   = var.project_id
  direction = "EGRESS"
  priority  = 110

  allow {
    protocol = "tcp"
    ports    = ["80"]
  }

  destination_ranges = ["0.0.0.0/0"]
  target_tags        = ["gitlab-runner"]
}

resource "google_compute_firewall" "runner_egress_deny_all" {
  name      = "${local.name_prefix}-fw-runner-egress-deny-all"
  network   = var.network
  project   = var.project_id
  direction = "EGRESS"
  # GCP はデフォルト egress 全許可のため deny-all で上書きする（AWS SG のデフォルト全拒否と同等）
  priority = 65534

  deny {
    protocol = "all"
  }

  destination_ranges = ["0.0.0.0/0"]
  target_tags        = ["gitlab-runner"]
}

# ============================================================
# GCE VM（GitLab Runner 本体）
# ============================================================

resource "google_compute_instance" "gitlab_runner" {
  name         = local.instance_name
  machine_type = var.machine_type
  zone         = var.zone
  project      = var.project_id

  tags = ["gitlab-runner"]

  boot_disk {
    initialize_params {
      image = "debian-cloud/debian-12"
      size  = 30
      type  = "pd-ssd"
      # disk_encryption_key 未指定（Google 管理鍵を使用）。
      # 起動ディスクは後から CMEK に変更できず VM 再作成が必要になる。
      # Staging では kms_key_self_link に module.kms の既存キーを指定すること。
    }
  }

  network_interface {
    subnetwork = var.subnetwork
    # external IP なし（Cloud NAT 経由でアウトバウンド通信）
  }

  service_account {
    email  = google_service_account.gitlab_runner.email
    scopes = ["cloud-platform"]
  }

  shielded_instance_config {
    enable_secure_boot          = true
    enable_vtpm                 = true
    enable_integrity_monitoring = true
  }

  metadata = {
    enable-oslogin = "TRUE"
    startup-script = templatefile("${path.module}/startup_script.sh.tpl", {
      project_id             = var.project_id
      environment            = var.environment
      gitlab_url             = var.gitlab_url
      gitlab_runner_version  = var.gitlab_runner_version
      zone                   = var.zone
      instance_name          = local.instance_name
      runner_token_secret_id = local.runner_token_secret_id
      concurrent_jobs        = var.concurrent_jobs

      extra_runner_token_secret_ids = var.extra_runner_token_secret_ids
      runner_limit                  = local.runner_limit
    })
  }

  labels = local.labels

  resource_policies = var.resource_policies

  depends_on = [
    time_sleep.runner_sa_user,
    google_secret_manager_secret_iam_member.runner_token_accessor,
    google_secret_manager_secret_iam_member.extra_runner_token_accessor,
  ]
}
