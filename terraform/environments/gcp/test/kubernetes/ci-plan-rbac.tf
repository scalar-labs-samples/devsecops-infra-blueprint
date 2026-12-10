# CI の refresh ありの plan（terraform_gcp_k8s_plan_refresh）用 SA に、Kubernetes の権限を与える。
#
# 1. 許可リストの namespace の Secret 読み取り: helm_release の refresh が Helm release Secret を読むため。
#    RBAC の list は Secret 名で絞れないので、その namespace の Secret が全部読める。
#    だから chart を有効化しても自動では足さず、行ごとにレビューする。
#    subject は plan_refresh SA だけにする。MR の plan 用 SA は全ブランチから impersonate できるため（global/gcp）。
# 2. vault への port-forward: CI が Vault に接続するため。
# 3. kong ns の Service 読み取り: MR の plan 用 SA にも与える（下の注記）。
#
# MR の plan（-refresh=false）はこの権限を使わない。足し忘れても MR は緑のままなので、
# 下の precondition で止める（実際に足し忘れが何度か漏れた）。

locals {
  # 変数にしない。project_id と食い違うと別環境の SA を指すため。
  ci_plan_refresh_sa_email = "infra-terraform-plan-refresh@${var.project_id}.iam.gserviceaccount.com"
  # MR の plan 用 SA（terraform/global/gcp/main.tf の google_service_account.ci_plan）。
  ci_plan_sa_email = "infra-terraform-plan@${var.project_id}.iam.gserviceaccount.com"

  # キー: for_each 用の識別子 / chart: helm_charts のキー（enabled のときだけ Role を作る）
  # 各行のコメント: その namespace で一緒に読めるようになる Secret
  ci_plan_refresh_release_namespaces = {
    "kyverno"          = { chart = "kyverno", module_namespace = module.kubernetes_kyverno.namespace }
    "kong"             = { chart = "kong_operator", module_namespace = module.kubernetes_kong.namespace }
    "external-secrets" = { chart = "external_secrets", module_namespace = module.kubernetes_external_secrets.namespace }
    # velero-repo-credentials（Kopia の鍵。既定の固定文字列なので秘密ではない。独自の鍵にするならこの行を見直す）。
    # 認証情報 Secret を作る values は modules/kubernetes/velero の precondition が止める。
    "velero"              = { chart = "velero", module_namespace = module.kubernetes_velero.namespace }
    "snapshot-controller" = { chart = "velero", module_namespace = module.kubernetes_velero.snapshot_controller_namespace }
    "vault"               = { chart = "vault", module_namespace = module.kubernetes_vault.namespace }
    # DB 接続情報
    "scalardb" = { chart = "scalardb", module_namespace = module.kubernetes_scalardb.namespace }
    # scalardb-analytics-server-secret（ライセンスキー・カタログ DB のパスワード）。plan_refresh SA が
    # この namespace の Secret を全部読めるようになる。載せるキーを secret_keys で絞るのはこの範囲を狭める理由でもある。
    "scalardb-analytics" = { chart = "scalardb_analytics", module_namespace = module.kubernetes_scalardb_analytics.namespace }
    # Keycloak 管理者パスワード、kong-kubecost の client secret（keycloak-config-cli-kong-kubecost-secret）
    "auth" = { chart = "keycloak", module_namespace = module.kubernetes_keycloak.namespace }
    # gitlab-observability-secret（GitLab PAT）
    "monitoring" = { chart = "monitoring", module_namespace = module.kubernetes_monitoring.namespace }
    # chart 同梱の公開 API キー・メトリクス設定・local-store の宛先、Kong の openid-connect 用の
    # kubecost-oidc-client（client_id / client_secret）と kubecost-oidc-session（session_secret）。webhook は ConfigMap。
    "kubecost" = { chart = "kubecost", module_namespace = module.kubecost.namespace }
    # release の保管先だけ。Secret は Helm release Secret 以外に無い（VPA オブジェクトは対象の namespace 側）。
    "vpa" = { chart = "vpa", module_namespace = module.kubernetes_vpa.namespace }
  }

  ci_plan_refresh_namespaces = { for k, v in local.ci_plan_refresh_release_namespaces : k => v.module_namespace if local.chart_enabled[v.chart] }

  # Helm release を作らない chart はここに入れて precondition から外す。
  ci_plan_refresh_exempt_charts = []

  # 有効なのに許可リストに無い chart。enabled が読めないものは有効とみなす。
  # chart 単位でしか見ないので、1 chart で複数 ns に release を置く module（velero）は
  # ns の数だけ行を足す。2 本目の ns の足し忘れはこのガードでは止まらない。
  ci_plan_refresh_missing_charts = [
    for k, v in var.helm_charts : k
    if try(tobool(v.enabled), true)
    && !contains([for r in local.ci_plan_refresh_release_namespaces : r.chart], k)
    && !contains(local.ci_plan_refresh_exempt_charts, k)
  ]
}

# SA の実在確認。RBAC は存在しない subject でも作れてしまい、改名されると 403 の原因が読めなくなる。
data "google_service_account" "ci_plan_refresh" {
  account_id = local.ci_plan_refresh_sa_email
}

# 許可リストの足し忘れを plan で止める。data source に付けると module output を参照するため
# 読み取りが apply 時に回り、email を使う RoleBinding が毎回 (known after apply) になる。
resource "terraform_data" "ci_plan_refresh_allowlist_guard" {
  lifecycle {
    precondition {
      condition     = length(local.ci_plan_refresh_missing_charts) == 0
      error_message = "helm_charts で有効な ${join(", ", local.ci_plan_refresh_missing_charts)} が ci-plan-rbac.tf の ci_plan_refresh_release_namespaces にありません。refresh ありの plan が Helm release Secret を読めず 403 になります。namespace にある Secret を確かめて行を足してください。"
    }
  }
}

data "google_service_account" "ci_plan" {
  account_id = local.ci_plan_sa_email
}

resource "kubernetes_role" "ci_plan_refresh_helm_release_read" {
  for_each = local.ci_plan_refresh_namespaces

  metadata {
    name      = "infra-ci-plan-refresh-helm-release-read"
    namespace = each.value
  }

  # refresh はラベル検索と取得だけ。
  rule {
    api_groups = [""]
    resources  = ["secrets"]
    verbs      = ["get", "list"]
  }
}

resource "kubernetes_role_binding" "ci_plan_refresh_helm_release_read" {
  for_each = local.ci_plan_refresh_namespaces

  metadata {
    name      = "infra-ci-plan-refresh-helm-release-read"
    namespace = each.value
  }

  role_ref {
    api_group = "rbac.authorization.k8s.io"
    kind      = "Role"
    name      = kubernetes_role.ci_plan_refresh_helm_release_read[each.key].metadata[0].name
  }

  # GKE は Google の SA をメールアドレスの User として扱う。
  subject {
    api_group = "rbac.authorization.k8s.io"
    kind      = "User"
    name      = data.google_service_account.ci_plan_refresh.email
  }
}

# vault への port-forward。SA の IAM は roles/viewer 相当で portForward を持たず、
# 無いと CI の症状が「Vault not ready」に化ける。IAM に足すと project 全体に効くので RBAC で与える。
resource "kubernetes_role" "ci_plan_refresh_vault_portforward" {
  count = var.helm_charts.vault.enabled ? 1 : 0

  depends_on = [module.kubernetes_vault]

  metadata {
    name      = "infra-ci-plan-refresh-vault-portforward"
    namespace = module.kubernetes_vault.namespace
  }

  # 宛先の解決に使う。roles/viewer でも読めるが、IAM に依存させない。
  rule {
    api_groups = [""]
    resources  = ["pods", "services"]
    verbs      = ["get", "list"]
  }

  rule {
    api_groups = [""]
    resources  = ["pods/portforward"]
    verbs      = ["create"]
  }
}

resource "kubernetes_role_binding" "ci_plan_refresh_vault_portforward" {
  count = var.helm_charts.vault.enabled ? 1 : 0

  metadata {
    name      = "infra-ci-plan-refresh-vault-portforward"
    namespace = module.kubernetes_vault.namespace
  }

  role_ref {
    api_group = "rbac.authorization.k8s.io"
    kind      = "Role"
    name      = kubernetes_role.ci_plan_refresh_vault_portforward[0].metadata[0].name
  }

  subject {
    api_group = "rbac.authorization.k8s.io"
    kind      = "User"
    name      = data.google_service_account.ci_plan_refresh.email
  }
}

# module.kong_ingress_address が kong ns の Service を list する。データソースは
# -refresh=false でも読まれるので plan SA にも与える（Secret と違い全ブランチに見えて問題ない）。
# roles/viewer でも読めるが、IAM を絞ったときに 403 にならないよう RBAC で自足させる。
resource "kubernetes_role" "ci_plan_kong_ingress_svc_read" {
  count = var.helm_charts.kong_operator.enabled ? 1 : 0

  metadata {
    name      = "infra-ci-plan-kong-ingress-svc-read"
    namespace = module.kubernetes_kong.namespace
  }

  rule {
    api_groups = [""]
    resources  = ["services"]
    verbs      = ["get", "list"]
  }
}

resource "kubernetes_role_binding" "ci_plan_kong_ingress_svc_read" {
  count = var.helm_charts.kong_operator.enabled ? 1 : 0

  metadata {
    name      = "infra-ci-plan-kong-ingress-svc-read"
    namespace = module.kubernetes_kong.namespace
  }

  role_ref {
    api_group = "rbac.authorization.k8s.io"
    kind      = "Role"
    name      = kubernetes_role.ci_plan_kong_ingress_svc_read[0].metadata[0].name
  }

  subject {
    api_group = "rbac.authorization.k8s.io"
    kind      = "User"
    name      = data.google_service_account.ci_plan.email
  }

  subject {
    api_group = "rbac.authorization.k8s.io"
    kind      = "User"
    name      = data.google_service_account.ci_plan_refresh.email
  }
}
