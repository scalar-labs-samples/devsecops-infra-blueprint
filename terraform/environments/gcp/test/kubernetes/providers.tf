provider "google" {
  project = var.project_id
  region  = var.region
}

# WIF 認証済みの google プロバイダーのアクセストークンを helm/kubernetes/kubectl に渡す。
# AWS 版の aws eks get-token に相当する短命トークン方式。gke-gcloud-auth-plugin 不要。
data "google_client_config" "default" {}

provider "helm" {
  kubernetes {
    host                   = module.platform_contract.platform_secrets.kubernetes_host
    cluster_ca_certificate = base64decode(module.platform_contract.platform_secrets.kubernetes_ca)
    token                  = data.google_client_config.default.access_token
  }
}

provider "kubernetes" {
  host                   = module.platform_contract.platform_secrets.kubernetes_host
  cluster_ca_certificate = base64decode(module.platform_contract.platform_secrets.kubernetes_ca)
  token                  = data.google_client_config.default.access_token
}

provider "kubectl" {
  host                   = module.platform_contract.platform_secrets.kubernetes_host
  cluster_ca_certificate = base64decode(module.platform_contract.platform_secrets.kubernetes_ca)
  token                  = data.google_client_config.default.access_token
  load_config_file       = false
}

# Vault Provider
# skip_child_token = true のため token 無しでも configure は成功する。ただし
# 「接続しない plan」が成立するのは state に vault_* が無い間だけで、apply 済みの今は
# vault_kubernetes_auth_backend_config の CustomizeDiff が版の取得（= token 必須の経路）を
# 要求する。認証しないジョブは下の vault_version_override でそこを迂回する。
# 認証は bootstrap 時のみ token、通常は GCP auth method。jwt を明示的に渡すのは
# GCP 版 provider が ambient credential から署名できないため（var.vault_login_jwt 参照）。
provider "vault" {
  address          = var.vault_address
  skip_child_token = true # false に戻すなら gitlab_ci policy に auth/token/create の update を戻す
  token            = var.vault_bootstrap_token != "" ? var.vault_bootstrap_token : null

  # Vault に認証しない plan（MR 側）だけが値を渡す。渡さないと
  # vault_kubernetes_auth_backend_config の CustomizeDiff で provider が panic する
  # （理由は variables.tf の vault_version_override）。認証するジョブは空文字のままにし、
  # 実サーバーから版を取らせる。
  vault_version_override = var.vault_version_override != "" ? var.vault_version_override : null

  # jwt と role は両方揃ったときだけ auth_login_gcp を出す。role 未指定を
  # apply 用 write role にフォールバックさせない（入力が欠けたら強い方へ倒れる向きを作らない）。
  # 実害は Vault 側が aud と role の不一致で拒否するため fail-closed に留まるが、
  # deny-by-default に反するので条件そのものを塞ぐ。
  dynamic "auth_login_gcp" {
    for_each = var.helm_charts.vault.enabled && var.vault_bootstrap_token == "" && var.vault_login_jwt != "" && var.vault_login_role != "" ? [1] : []
    content {
      # plan(refresh) と apply で別 role（別 SA・別 policy）を使うため固定名にしない。
      # CI 側で vault_login_jwt を渡すときは vault_login_role も同じ role 名で渡すこと
      # （vault-login-jwt.sh の aud=https://vault/<role> と食い違うと login が拒否される）。
      role = var.vault_login_role
      # jwt を書くと credentials（GOOGLE_APPLICATION_CREDENTIALS を既定値に取る）と
      # ConflictsWith になる。呼び出し側は ADC をこの env 以外で渡すこと
      # （CI は GOOGLE_CREDENTIALS。.gitlab-ci.yml の .gcp_terraform_k8s_vault_base）。
      jwt = var.vault_login_jwt
    }
  }
}
