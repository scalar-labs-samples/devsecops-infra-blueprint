# ============================================================
# KV Secrets Engine
# ============================================================
# アプリケーションシークレットを保存する KV v2 エンジン（secret/ パス）

resource "vault_mount" "kv" {
  count = var.enabled ? 1 : 0

  path        = "secret"
  type        = "kv-v2"
  description = "KV v2 secrets engine for application secrets"
  # destroy 前に vault kv metadata delete で全シークレット削除が必要（provider が force_destroy 未サポート）
}

# ============================================================
# ESO Policy
# ============================================================
# ESO が ExternalSecret 経由で読み取るパスのみを許可する
#
# Kyverno のレジストリ認証（secret/data/{env}/gitlab-registry）もこのポリシーで読む。
# 専用の Kubernetes auth role は作らない。Vault に認証するのは ESO 本体だけで、
# Kyverno は生成済み Secret を API から読むだけのため。
# 許可はコンポーネント単位（eso_secret_components）。ExternalSecret の remoteRef.key との
# 食い違うと、ExternalSecret が Vault から値を読めない。

locals {
  # 各モジュールの ExternalSecret が remoteRef.key に指定しているコンポーネント名。
  # ここに無いパスを ExternalSecret が参照すると解決に失敗して Pod が起動しないため、
  # remoteRef.key を追加・変更したときは必ずこのリストも更新すること。
  eso_secret_components = [
    "kong",     # modules/kubernetes/kong-konnect
    "keycloak", # modules/kubernetes/keycloak
    # kong-oidc-grafana はここに入れない。session_secret も同居するパスのため、
    # modules/kubernetes/kong-oidc-grafana が auth ns 専用の SecretStore / Vault role
    # （eso-kong-oidc-grafana-policy）で読む。ここに足すと ClusterSecretStore を参照できる
    # 全 namespace から session_secret が読めてしまう。
    "kong-oidc-kubecost",     # modules/kubernetes/keycloak-config-cli（auth ns）, kubecost（kubecost ns の Kong openid-connect 用）
    "scalardb",               # modules/kubernetes/scalardb, scalardb-analytics
    "scalardb-dynamo",        # modules/kubernetes/scalardb
    "scalardb-dynamo-schema", # modules/kubernetes/scalardb
    "scalardb-analytics",     # modules/kubernetes/scalardb-analytics
    # AWS は の 2/2-b-2 で Secrets Manager（cloud-secrets）に移したが、
    # metering_remote_secret_key を渡さない環境（Azure）は Vault のこのパスを引き続き読む
    "scalardb-analytics-metering", # modules/kubernetes/scalardb-analytics（cloud store 未使用の環境のみ）
    "scalar-manager",              # modules/kubernetes/scalar-manager
    "gitlab-observability",        # modules/kubernetes/monitoring
    "grafana",                     # modules/kubernetes/kube-prometheus-stack
    "alertmanager/slack",          # modules/kubernetes/kube-prometheus-stack
    "gitlab-registry",             # modules/kubernetes/kyverno-registry-credentials
    "apps/dummy-backend/registry", # kubernetes/staging/base/onboarding/dummy-backend/externalsecret.yaml
  ]
}

resource "vault_policy" "eso" {
  count = var.enabled ? 1 : 0

  name = "eso-policy"

  policy = join("\n", [
    for component in local.eso_secret_components :
    <<-EOT
      path "secret/data/${var.environment}/${component}" {
        capabilities = ["read"]
      }
    EOT
  ])
}

# ============================================================
# Kubernetes Auth Backend
# ============================================================
# ESO Pod が Vault に認証するための Kubernetes auth method

resource "vault_auth_backend" "kubernetes" {
  count = var.enabled ? 1 : 0

  type = "kubernetes"
}

resource "vault_kubernetes_auth_backend_config" "config" {
  count = var.enabled ? 1 : 0

  backend = vault_auth_backend.kubernetes[0].path
  # Vault Pod は EKS 内で動作するため、クラスター内部 DNS で指定する
  kubernetes_host = "https://kubernetes.default.svc.cluster.local:443"
}

resource "vault_kubernetes_auth_backend_role" "eso" {
  count = var.enabled ? 1 : 0

  backend                          = vault_auth_backend.kubernetes[0].path
  role_name                        = "eso-role"
  bound_service_account_names      = [var.eso_service_account_name]
  bound_service_account_namespaces = [var.eso_namespace]
  token_policies                   = [vault_policy.eso[0].name]
  token_ttl                        = 3600
  token_max_ttl                    = 86400

  depends_on = [vault_kubernetes_auth_backend_config.config]
}

# ============================================================
# Kong（KongVault 用 Kubernetes Auth Role）
# ============================================================
# KongVault（kubernetes/staging/base/kong/vault.yaml の kube_role）が Kong DataPlane の {vault://...} 解決に使う。
# 元は CSI 用の role / policy だったが、CSI を撤廃した後もこれだけは使われるので残す。
# role_name の "kong-role" は vault.yaml が直書きしているので変えない。
#
# policy 名は csi-kong-policy → kong-policy に 2 段で移した。1 回の apply で付け替えると、
# 旧 policy の destroy が role の update より先に走り（Terraform 1.14 + ローカル Vault で実測）、その間 Kong が
# kong-oidc-grafana を読めない。1 本目で新旧の両方を role に付け、token_max_ttl 以上空けて旧 policy を外した。
resource "vault_policy" "kong" {
  count = var.enabled ? 1 : 0

  name = "kong-policy"

  policy = <<-EOT
    path "secret/data/${var.environment}/kong-oidc-grafana" {
      capabilities = ["read"]
    }
  EOT
}

resource "vault_kubernetes_auth_backend_role" "kong" {
  count = var.enabled ? 1 : 0

  backend                          = vault_auth_backend.kubernetes[0].path
  role_name                        = "kong-role"
  bound_service_account_names      = ["kong-dataplane"]
  bound_service_account_namespaces = ["kong"]
  token_policies                   = [vault_policy.kong[0].name]
  token_ttl                        = 3600
  token_max_ttl                    = 86400

  depends_on = [vault_kubernetes_auth_backend_config.config]
}

# ============================================================
# CI / Operator 共通ポリシー
# ============================================================

# CI 用ポリシー: Terraform が管理する Vault リソースの CRUD のみ許可
resource "vault_policy" "gitlab_ci" {
  count = var.enabled ? 1 : 0
  name  = "gitlab-ci-policy"

  policy = <<-EOT
    path "sys/mounts/secret" {
      capabilities = ["read", "create", "update", "delete"]
    }
    path "sys/mounts/secret/tune" {
      capabilities = ["read", "create", "update"]
    }
    path "sys/policies/acl/*" {
      capabilities = ["read", "create", "update", "delete", "list"]
    }
    path "sys/auth" {
      capabilities = ["read"]
    }
    path "sys/mounts/auth/*" {
      capabilities = ["read"]
    }
    path "sys/auth/aws" {
      capabilities = ["read", "create", "update", "delete", "sudo"]
    }
    path "sys/auth/aws/*" {
      capabilities = ["read", "create", "update", "delete", "sudo"]
    }
    path "auth/aws/*" {
      capabilities = ["read", "create", "update", "delete", "list"]
    }
    path "sys/auth/kubernetes" {
      capabilities = ["read", "create", "update", "delete", "sudo"]
    }
    path "sys/auth/kubernetes/*" {
      capabilities = ["read", "create", "update", "delete", "sudo"]
    }
    path "auth/kubernetes/*" {
      capabilities = ["read", "create", "update", "delete", "list"]
    }
    path "sys/auth/gcp" {
      capabilities = ["read", "create", "update", "delete", "sudo"]
    }
    path "sys/auth/gcp/*" {
      capabilities = ["read", "create", "update", "delete", "sudo"]
    }
    path "auth/gcp/*" {
      capabilities = ["read", "create", "update", "delete", "list"]
    }
    # ScalarDB DynamoDB 用 IAM 認証情報（実行用・管理用）を Terraform が自動書き込みするために必要
    # CI が自ら生成した IAM Access Key のみを対象パスに書き込む（最小権限）
    # delete は db_type を dynamo から他に切り替えた際に Terraform 自身が
    # 削除する（vault_kv_secret_v2 リソースの destroy）ために必要
    path "secret/data/+/scalardb-dynamo" {
      capabilities = ["create", "update", "read", "delete"]
    }
    path "secret/metadata/+/scalardb-dynamo" {
      capabilities = ["read"]
    }
    path "secret/data/+/scalardb-dynamo-schema" {
      capabilities = ["create", "update", "read", "delete"]
    }
    path "secret/metadata/+/scalardb-dynamo-schema" {
      capabilities = ["read"]
    }
    # db_type=mysql のとき、JKS truststore パスワード（truststore_pass）を
    # data "vault_kv_secret_v2" で読むために必要（読み取りのみ、書き込みは operator が実施）
    path "secret/data/+/scalardb" {
      capabilities = ["read"]
    }
    path "secret/metadata/+/scalardb" {
      capabilities = ["read"]
    }
  EOT
}

# plan(refresh) 用ポリシー: gitlab_ci policy と同じ対象パスの読み取り・list のみ許可する。
# 全ブランチから impersonate できる plan SA が apply SA と同じ write policy を
# 共有していたため分離する。write を含む capability（create/update/delete/sudo）は持たせない。
# count は var.enable_plan_policy で制御する（variables.tf 参照）。
resource "vault_policy" "gitlab_ci_plan" {
  count = var.enabled && var.enable_plan_policy ? 1 : 0
  name  = "gitlab-ci-plan-policy"

  policy = <<-EOT
    path "sys/mounts/secret" {
      capabilities = ["read"]
    }
    path "sys/mounts/secret/tune" {
      capabilities = ["read"]
    }
    path "sys/policies/acl/*" {
      capabilities = ["read", "list"]
    }
    path "sys/auth" {
      capabilities = ["read"]
    }
    path "sys/mounts/auth/*" {
      capabilities = ["read"]
    }
    path "sys/auth/aws" {
      capabilities = ["read"]
    }
    path "sys/auth/aws/*" {
      capabilities = ["read"]
    }
    path "auth/aws/*" {
      capabilities = ["read", "list"]
    }
    path "sys/auth/kubernetes" {
      capabilities = ["read"]
    }
    path "sys/auth/kubernetes/*" {
      capabilities = ["read"]
    }
    path "auth/kubernetes/*" {
      capabilities = ["read", "list"]
    }
    path "sys/auth/gcp" {
      capabilities = ["read"]
    }
    path "sys/auth/gcp/*" {
      capabilities = ["read"]
    }
    path "auth/gcp/*" {
      capabilities = ["read", "list"]
    }
    # ScalarDB DynamoDB 用 IAM 認証情報。plan の refresh は既存値の読み取りのみで、
    # 書き込み・削除は apply 側（gitlab_ci policy）が行う。
    path "secret/data/+/scalardb-dynamo" {
      capabilities = ["read"]
    }
    path "secret/metadata/+/scalardb-dynamo" {
      capabilities = ["read"]
    }
    path "secret/data/+/scalardb-dynamo-schema" {
      capabilities = ["read"]
    }
    path "secret/metadata/+/scalardb-dynamo-schema" {
      capabilities = ["read"]
    }
    path "secret/data/+/scalardb" {
      capabilities = ["read"]
    }
    path "secret/metadata/+/scalardb" {
      capabilities = ["read"]
    }
  EOT
}

# operator 用ポリシー: 踏み台から vault kv put/get するための権限
resource "vault_policy" "operator" {
  count = var.enabled ? 1 : 0
  name  = "operator-policy"

  policy = <<-EOT
    path "secret/data/${var.environment}/*" {
      capabilities = ["read", "create", "update", "delete"]
    }
    path "secret/metadata/${var.environment}/*" {
      capabilities = ["read", "list", "delete"]
    }
  EOT
}

# ============================================================
# クラウド別 Auth Method
# ============================================================
# AWS / GCP の Auth Method（vault_auth_backend 等）と role は
# modules/{aws,gcp}/vault-auth に切り出している。Azure は呼び出し元とあわせて で作る。理由: auth backend の
# *_auth_backend_role はクラウドごとに別々の resource type で、値を素通しするだけでは
# 作れない（①素通しに収まらないため③分割）。切り出し先は gitlab_ci_policy_name /
# gitlab_ci_plan_policy_name / operator_policy_name（このモジュールの output）を
# 参照してポリシーとの実装上の対応を保つ。
#
# modules/{cloud}/vault-auth は kubernetes 層 root から呼ぶ（infra 層からは呼ばない）。
# 使う provider が aws / azurerm / google ではなく vault で、Vault 本体が起動済みでないと
# apply できないため。

# ============================================================
# Audit Log
# ============================================================
# アクセスログを PVC 内（/vault/data/）に永続化する
# vault_audit.file は CI 管理スコープから除外。
# 監査ログは operator が root トークンで一度だけ有効化する（CI に sudo を渡さないため）。
# 有効化コマンド: vault audit enable file file_path=/vault/data/audit.log
# TODO(Phase 3): fluentbit 導入時にログ転送・ローテーションを設定する

