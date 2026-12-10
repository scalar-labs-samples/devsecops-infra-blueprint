locals {
  # このルートが使う API。プロジェクト作成時の既定には含まれない。
  #
  # iamcredentials と sts はここのリソースからは参照されないが、
  # SA の impersonate と WIF のトークン交換という実行時経路で使う。
  # リソースを追っても出てこないため、CI が動き出すまで漏れに気づけない。
  required_apis = [
    "iam.googleapis.com",                  # SA・Workload Identity Pool
    "cloudresourcemanager.googleapis.com", # google_project_iam_member
    "iamcredentials.googleapis.com",       # SA の impersonate
    "sts.googleapis.com",                  # WIF のトークン交換
  ]
}

# ============================================================
# API 有効化
# ============================================================
# disable_on_destroy = false: API 無効化はデータ消失リスクがあるため行わない。
#
# 空のプロジェクトへの初回 apply だけは、ここより先に手で有効化する必要がある。
# state に既存リソースがあると refresh が iam / cloudresourcemanager を呼ぶため、
# この定義があっても plan 自体が 403 で落ちるという順序になる。
# scripts/setup-gcp-test.sh の enable-apis がその手順を持っている。

resource "google_project_service" "required" {
  for_each = toset(local.required_apis)

  project            = var.project_id
  service            = each.value
  disable_on_destroy = false
}

# ============================================================
# Workload Identity Pool
# ============================================================
# GitLab CI の OIDC トークンを GCP に信頼させるためのプール。
# AWS の aws_iam_openid_connect_provider に相当。
# ⚠️ bootstrap リソースのため CI 経由での管理不可。ローカルで apply すること。

resource "google_iam_workload_identity_pool" "gitlab" {
  depends_on = [google_project_service.required]

  workload_identity_pool_id = "gitlab-ci"
  display_name              = "GitLab CI"
  description               = "GitLab CI OIDC 認証用 Workload Identity Pool"

  # 削除後 30 日間 ID が予約され、同じ ID では作り直せない
  # （https://docs.cloud.google.com/iam/docs/manage-workload-identity-pools-providers）。
  # この層は CI から apply されずドリフト検出が無いため、-var-file の取り違えのような
  # 事故を apply の手前で止める。teardown 時はこのブロックを外すコミットを別に作り、
  # 消したあとに戻すこと。
  # この root では「消すと元に戻せない」リソース全部に同じブロックを付けている
  # （ID が予約されるもの・作り直すと別 identity になるもの）。件数は書かない
  # （増えたときに黙って嘘になる）。該当するものを足したら、このブロックも一緒に付けること。
  lifecycle {
    prevent_destroy = true
  }
}

# ============================================================
# Workload Identity Pool Provider
# ============================================================
# GitLab の OIDC エンドポイントを信頼するプロバイダー。
# attribute_condition でこのリポジトリのプロジェクトパスに限定し、
# 他プロジェクトの GitLab CI から impersonate できないようにする。

resource "google_iam_workload_identity_pool_provider" "gitlab" {
  workload_identity_pool_id          = google_iam_workload_identity_pool.gitlab.workload_identity_pool_id
  workload_identity_pool_provider_id = "gitlab-oidc"
  display_name                       = "GitLab OIDC"

  oidc {
    issuer_uri = "https://gitlab.com"
    # allowed_audiences は .gitlab-ci.yml の id_tokens.aud と一致させること。
    # 現在は "https://gitlab.com" を指定。
    allowed_audiences = ["https://gitlab.com"]
  }

  # attribute_mapping: GitLab OIDC クレームを GCP 属性にマッピングする。
  # google.subject には 127 バイト上限がある。GitLab の sub は
  # "project_path:<パス>:ref_type:branch:ref:<ブランチ名>" 形式で、本リポジトリの固定部だけで
  # 109 バイトあり、ブランチ名に使える予算は 18 文字しかない。実在するブランチはほぼ全て
  # 超えるため、sub をそのまま渡すと MR の plan がトークン交換の時点で失敗する
  # （"The size of mapped attribute google.subject exceeds the 127 bytes limit"）。
  # project_id は数値なので、ブランチ名が伸びても上限に届かない。
  #
  # 認可はここではなく principalSet 側で決めている（plan は attribute.project_path、
  # apply は attribute.sub）。attribute.sub は google.subject とは独立にマップされるため、
  # google.subject を変えても apply の main 限定は緩まない。
  attribute_mapping = {
    "google.subject"         = "assertion.project_id + ':' + assertion.ref"
    "attribute.sub"          = "assertion.sub"
    "attribute.project_path" = "assertion.project_path"
    "attribute.ref"          = "assertion.ref"
    "attribute.ref_type"     = "assertion.ref_type"
  }

  # このリポジトリの GitLab CI のみ許可する。
  attribute_condition = "assertion.project_path == \"${var.gitlab_project_path}\""

  # pool と同じ理由（30 日間 ID 予約）。
  lifecycle {
    prevent_destroy = true
  }
}

# ============================================================
# CI 用 Service Account（plan）
# ============================================================
# terraform plan 専用。全ブランチの MR から使用可能。read-only 権限のみ。
# AWS の infra-terraform-plan IAM ロールに相当。

resource "google_service_account" "ci_plan" {
  depends_on = [google_project_service.required]

  account_id   = "infra-terraform-plan"
  display_name = "CI Terraform plan (read-only, all branches)"
  description  = "GitLab CI terraform plan 専用 SA。read-only 権限のみ付与。"

  # account_id は即再利用できるが、作り直すと uniqueId が変わり別 identity になるため、
  # この root の外で付けた権限（他 project の binding・GKE RBAC）を引き継がず、同名で作った
  # 時点で元の SA の undelete も塞がる
  # （https://docs.cloud.google.com/iam/docs/service-accounts-delete-undelete）。
  lifecycle {
    prevent_destroy = true
  }
}

resource "google_project_iam_member" "ci_plan" {
  for_each = toset(var.ci_plan_sa_roles)

  project = var.project_id
  role    = each.value
  member  = "serviceAccount:${google_service_account.ci_plan.email}"
}

# plan SA への WIF impersonate を全ブランチに許可する。
# この SA に Kubernetes RBAC を与えないこと。与えた範囲がそのまま
# 「ブランチを push できる人が読める範囲」になる。
resource "google_service_account_iam_member" "ci_plan_wif" {
  service_account_id = google_service_account.ci_plan.name
  role               = "roles/iam.workloadIdentityUser"
  member             = "principalSet://iam.googleapis.com/${google_iam_workload_identity_pool.gitlab.name}/attribute.project_path/${var.gitlab_project_path}"
}

# ============================================================
# CI 用 Service Account（apply）
# ============================================================
# terraform apply 専用。main ブランチからのみ使用可能（ref_type + ref で制限）。
# AWS の infra-terraform-apply IAM ロールに相当。

resource "google_service_account" "ci_apply" {
  depends_on = [google_project_service.required]

  account_id   = "infra-terraform-apply"
  display_name = "CI Terraform apply (main branch only)"
  description  = "GitLab CI terraform apply 専用 SA。main ブランチからのみ impersonate 可能。"

  # ci_plan と同じ理由。
  lifecycle {
    prevent_destroy = true
  }
}

resource "google_project_iam_member" "ci_apply" {
  for_each = toset(var.ci_apply_sa_roles)

  project = var.project_id
  role    = each.value
  member  = "serviceAccount:${google_service_account.ci_apply.email}"
}

# Firewall と VM 用の権限は予定義ロールを使わず個別に列挙する。
# compute.securityAdmin は Cloud Armor と組織ファイアウォールポリシー、
# compute.instanceAdmin.v1 は backupdr やスナップショット系まで含むため。
#
resource "google_project_iam_custom_role" "ci_apply" {
  role_id     = "infraTerraformApply"
  title       = "Terraform apply: additional permissions"
  description = "apply 用 SA の追加権限。403 で要求されたもの、または provider が呼ぶ API の必要権限を列挙する。"
  permissions = var.ci_apply_permissions

  # 削除後 44 日間 role_id が予約され、同じ ID では作り直せない。
  # project は ForceNew なので project_id 取り違えで replace 対象になる。
  # https://docs.cloud.google.com/iam/docs/roles-overview#custom
  lifecycle {
    prevent_destroy = true
  }
}

resource "google_project_iam_member" "ci_apply_custom" {
  project = var.project_id
  role    = google_project_iam_custom_role.ci_apply.id
  member  = "serviceAccount:${google_service_account.ci_apply.email}"
}

# plan 側も予定義ロールが過大な領域だけカスタムロールで賄う。read-only の権限のみ。
resource "google_project_iam_custom_role" "ci_plan" {
  role_id     = "infraTerraformPlan"
  title       = "Terraform plan: additional read-only permissions"
  description = "plan 用 SA の追加権限。403 で実際に要求されたものだけを列挙する。"
  permissions = var.ci_plan_permissions

  # ci_apply と同じ理由（44 日間 role_id 予約）。
  lifecycle {
    prevent_destroy = true
  }
}

resource "google_project_iam_member" "ci_plan_custom" {
  project = var.project_id
  role    = google_project_iam_custom_role.ci_plan.id
  member  = "serviceAccount:${google_service_account.ci_plan.email}"
}

# refresh を伴う plan 専用。Kubernetes RBAC（helm リリース Secret の読み取り）を持つのは
# この SA だけで、全ブランチから impersonate できる ci_plan には持たせない。
# 権限セットは ci_plan と同一で、違うのは impersonate できる ref だけ。
resource "google_service_account" "ci_plan_refresh" {
  depends_on = [google_project_service.required]

  account_id   = "infra-terraform-plan-refresh"
  display_name = "CI Terraform plan with refresh (read-only, main branch only)"
  description  = "GitLab CI terraform plan 専用 SA（refresh あり）。read-only 権限のみ付与。main ブランチからのみ impersonate 可能。"

  # ci_plan と同じ理由。
  lifecycle {
    prevent_destroy = true
  }
}

resource "google_project_iam_member" "ci_plan_refresh" {
  for_each = toset(var.ci_plan_sa_roles)

  project = var.project_id
  role    = each.value
  member  = "serviceAccount:${google_service_account.ci_plan_refresh.email}"
}

resource "google_project_iam_member" "ci_plan_refresh_custom" {
  project = var.project_id
  role    = google_project_iam_custom_role.ci_plan.id
  member  = "serviceAccount:${google_service_account.ci_plan_refresh.email}"
}

# Helm release Secret の読み取りを IAM では与えない。GKE は IAM と Kubernetes RBAC を
# 「和」で認可し、IAM は namespace にスコープできないため、project レベルに
# container.secrets.get/list を付けると k8s 層の namespace allowlist
# （environments/gcp/test/kubernetes/ci-plan-rbac.tf）が効かなくなる。
# 与えるのは RBAC 側だけ。plan(refresh) の 403 も
# 「... in Cloud IAM or a Kubernetes RBAC role with verb "list"」と後者を認めている。

# main ブランチのみに限定する（apply SA と同じ形）。
resource "google_service_account_iam_member" "ci_plan_refresh_wif" {
  service_account_id = google_service_account.ci_plan_refresh.name
  role               = "roles/iam.workloadIdentityUser"
  member             = "principalSet://iam.googleapis.com/${google_iam_workload_identity_pool.gitlab.name}/attribute.sub/project_path:${var.gitlab_project_path}:ref_type:branch:ref:main"
}

# apply SA への WIF impersonate を main ブランチのみに限定する。
resource "google_service_account_iam_member" "ci_apply_wif" {
  service_account_id = google_service_account.ci_apply.name
  role               = "roles/iam.workloadIdentityUser"
  member             = "principalSet://iam.googleapis.com/${google_iam_workload_identity_pool.gitlab.name}/attribute.sub/project_path:${var.gitlab_project_path}:ref_type:branch:ref:main"
}

# デフォルト Compute SA への actAs。ノードの SA を指定しないクラスター作成（一時プール）は、これが無いと
# 拒否される。cluster の node_config で専用 SA を指定すれば要らない（どちらも実測）。
# 専用 SA を持つ VM・ノード（Runner・踏み台・Dataproc・GKE ノードプール）の actAs は、
# SA を作るモジュール側が instance_creator_members / cluster_creator_members で付与する
# （modules/gcp/gitlab-runner・network・dataproc・kubernetes-cluster）。
#
# ci_apply_sa_roles に roles/iam.serviceAccountUser を入れるとプロジェクト内の
# 全 SA に actAs できてしまうため、この 1 本に絞って付与する。
data "google_project" "current" {
  project_id = var.project_id
}

resource "google_service_account_iam_member" "ci_apply_default_compute_user" {
  service_account_id = "projects/${var.project_id}/serviceAccounts/${data.google_project.current.number}-compute@developer.gserviceaccount.com"
  role               = "roles/iam.serviceAccountUser"
  member             = "serviceAccount:${google_service_account.ci_apply.email}"
}

# ============================================================
# 人間向け IAM
# ============================================================
# apply SA が roles/resourcemanager.projectIamAdmin を持つため、CI から apply できると
# CI が自分に権限を足せる。WIF Pool と同じくローカル apply 専任とする。

resource "google_project_iam_member" "human_viewers" {
  for_each = toset(var.project_viewers)

  project = var.project_id
  role    = "roles/viewer"
  member  = each.value
}

resource "google_service_account_iam_member" "plan_impersonators" {
  for_each = toset(var.terraform_operators)

  service_account_id = google_service_account.ci_plan.name
  role               = "roles/iam.serviceAccountTokenCreator"
  member             = each.value
}

resource "google_service_account_iam_member" "apply_impersonators" {
  for_each = toset(var.terraform_appliers)

  service_account_id = google_service_account.ci_apply.name
  role               = "roles/iam.serviceAccountTokenCreator"
  member             = each.value
}
