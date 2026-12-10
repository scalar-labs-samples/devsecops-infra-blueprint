# クラスタに接続せず、kong_gateway の validation・guard と、公開で作るリソースの形を plan で固定する。
# 実行: cd terraform/modules/kubernetes/kubecost && terraform init -backend=false && terraform test
mock_provider "kubernetes" {}
mock_provider "helm" {}

variables {
  enabled       = true
  chart_version = "3.2.4"
  cluster_id    = "test"
  storage_class = "standard"
  kong_gateway = {
    subdomain            = "kubecost"
    external_url         = "http://kubecost.example.com"
    allowed_cidrs        = ["203.0.113.5/32"]
    oidc_issuer          = "http://keycloak-keycloakx-http.auth.svc.cluster.local:80/realms/infra-test"
    oidc_external_issuer = "http://keycloak.example.com/realms/infra-test"
  }
  secret_store_name   = "vault-backend"
  secret_store_ready  = true
  vault_secret_prefix = "test"
}

run "exposed_creates_everything" {
  command = plan

  assert {
    condition = (
      length(kubernetes_manifest.oidc_plugin) == 1
      && length(kubernetes_manifest.ip_restriction_plugin) == 1
      && length(kubernetes_manifest.deny_alerts_plugin) == 1
      && length(kubernetes_manifest.httproute) == 1
      && length(kubernetes_manifest.httproute_deny_alerts) == 1
      && length(kubernetes_manifest.oidc_client_secret) == 1
      && length(kubernetes_manifest.oidc_session_secret) == 1
      && length(kubernetes_network_policy.ingress_kong_frontend) == 1
    )
    error_message = "公開するのに必要なリソースが揃っていません。"
  }

  # Kyverno の 3 つのガードレールが読む namespace ラベル。
  assert {
    condition = (
      kubernetes_namespace.this[0].metadata[0].labels["example.io/kong-gateway"] == "true"
      && kubernetes_namespace.this[0].metadata[0].labels["example.io/subdomain"] == "kubecost"
      && kubernetes_namespace.this[0].metadata[0].labels["example.io/require-auth"] == "true"
      && kubernetes_namespace.this[0].metadata[0].labels["example.io/require-ip-restriction"] == "true"
    )
    error_message = "namespace のラベルが Kyverno のガードレールの期待とずれています。"
  }

  # Kyverno: 認証プラグイン名は oidc を含む、ip-restriction は要素として完全一致。両方のルートに付く。
  assert {
    condition = alltrue([
      for r in [kubernetes_manifest.httproute[0], kubernetes_manifest.httproute_deny_alerts[0]] :
      can(regex("oidc", r.manifest.metadata.annotations["konghq.com/plugins"]))
      && contains(split(",", r.manifest.metadata.annotations["konghq.com/plugins"]), "ip-restriction")
    ])
    error_message = "HTTPRoute の konghq.com/plugins に oidc 系と ip-restriction が揃っていません。"
  }

  # Slack webhook を返す API の拒否: PathPrefix と %2F の正規表現の両方。
  assert {
    condition = (
      toset([for m in kubernetes_manifest.httproute_deny_alerts[0].manifest.spec.rules[0].matches : "${m.path.type} ${m.path.value}"])
      == toset(["PathPrefix /model/v3/alerts", "RegularExpression /.*%2[Ff].*"])
    )
    error_message = "拒否ルートの match が PathPrefix /model/v3/alerts と %2F の正規表現の 2 本になっていません。"
  }

  # roles_claim を書き忘れる（既定の ["roles"] に戻る）と、管理者も含めて全員 403 になる。
  assert {
    condition = (
      jsonencode(kubernetes_manifest.oidc_plugin[0].manifest.config.roles_claim) == jsonencode(["resource_access", "kong-kubecost", "roles"])
      && jsonencode(kubernetes_manifest.oidc_plugin[0].manifest.config.roles_required) == jsonencode(["kubecost-admin"])
      && jsonencode(kubernetes_manifest.oidc_plugin[0].manifest.config.audience_required) == jsonencode(["kong-kubecost"])
    )
    error_message = "openid-connect の roles_claim / roles_required / audience_required が設計とずれています。"
  }

  # ip-restriction は openid-connect より先に動かす（既定の priority では認証が先で、許可外の IP でもログインまで進む）。
  # Keycloak の client が PKCE を必須にしているので、Kong 側でも明示する。
  assert {
    condition = (
      jsonencode(kubernetes_manifest.ip_restriction_plugin[0].manifest.ordering.before.access) == jsonencode(["openid-connect"])
      && kubernetes_manifest.oidc_plugin[0].manifest.config.require_proof_key_for_code_exchange == true
    )
    error_message = "ip-restriction の ordering.before.access が openid-connect でない、または require_proof_key_for_code_exchange が true でありません。"
  }

  # test は HTTP。Secure が付くとブラウザが Cookie を返さず、ログインが成立しない。既定に任せず両方の Cookie で固定する。
  assert {
    condition = alltrue([
      for c in ["session", "authorization"] :
      kubernetes_manifest.oidc_plugin[0].manifest.config["${c}_cookie_secure"] == false
      && kubernetes_manifest.oidc_plugin[0].manifest.config["${c}_cookie_http_only"] == true
      && kubernetes_manifest.oidc_plugin[0].manifest.config["${c}_cookie_same_site"] == "Lax"
    ])
    error_message = "session / authorization の Cookie が Secure=false・HttpOnly・SameSite=Lax で固定されていません。"
  }

  # password を入れない。
  assert {
    condition     = !contains(kubernetes_manifest.oidc_plugin[0].manifest.config.auth_methods, "password")
    error_message = "auth_methods に password が入っています。"
  }

  # 秘密は config に書かず Secret から足す。
  assert {
    condition = (
      !contains(keys(kubernetes_manifest.oidc_plugin[0].manifest.config), "client_secret")
      && !contains(keys(kubernetes_manifest.oidc_plugin[0].manifest.config), "session_secret")
      && !contains(keys(kubernetes_manifest.oidc_plugin[0].manifest.config), "client_id")
      && toset([for p in kubernetes_manifest.oidc_plugin[0].manifest.configPatches : p.path]) == toset(["/client_id", "/client_secret", "/session_secret"])
    )
    error_message = "秘密が config に直書きされている、または configPatches の対象が client_id / client_secret / session_secret でありません。"
  }
}

run "not_exposed_creates_nothing" {
  command = plan
  variables {
    kong_gateway = null
  }

  assert {
    condition = (
      length(kubernetes_manifest.oidc_plugin) == 0
      && length(kubernetes_manifest.httproute) == 0
      && length(kubernetes_manifest.httproute_deny_alerts) == 0
      && length(kubernetes_manifest.oidc_client_secret) == 0
      && length(kubernetes_network_policy.ingress_kong_frontend) == 0
      && length(kubernetes_namespace.this[0].metadata[0].labels) == 0
    )
    error_message = "公開しないのに公開用のリソースまたは namespace ラベルがあります。"
  }
}

run "disabled_creates_nothing" {
  command = plan
  variables {
    enabled = false
  }

  assert {
    condition     = length(kubernetes_manifest.oidc_plugin) == 0 && length(kubernetes_manifest.httproute) == 0
    error_message = "enabled = false なのに公開用のリソースがあります。"
  }
}

run "secret_store_not_ready_is_rejected" {
  command = plan
  variables {
    secret_store_ready = false
  }
  expect_failures = [terraform_data.kong_gateway_guard]
}

run "empty_vault_prefix_is_rejected" {
  command = plan
  variables {
    vault_secret_prefix = ""
  }
  expect_failures = [terraform_data.kong_gateway_guard]
}

run "empty_allowed_cidrs_is_rejected" {
  command = plan
  variables {
    kong_gateway = {
      subdomain            = "kubecost"
      external_url         = "http://kubecost.example.com"
      allowed_cidrs        = []
      oidc_issuer          = "http://keycloak-keycloakx-http.auth.svc.cluster.local:80/realms/infra-test"
      oidc_external_issuer = "http://keycloak.example.com/realms/infra-test"
    }
  }
  expect_failures = [var.kong_gateway]
}

run "host_bits_cidr_is_rejected" {
  command = plan
  variables {
    kong_gateway = {
      subdomain            = "kubecost"
      external_url         = "http://kubecost.example.com"
      allowed_cidrs        = ["203.0.113.5/24"]
      oidc_issuer          = "http://keycloak-keycloakx-http.auth.svc.cluster.local:80/realms/infra-test"
      oidc_external_issuer = "http://keycloak.example.com/realms/infra-test"
    }
  }
  expect_failures = [var.kong_gateway]
}

run "allow_all_cidr_is_rejected" {
  command = plan
  variables {
    kong_gateway = {
      subdomain            = "kubecost"
      external_url         = "http://kubecost.example.com"
      allowed_cidrs        = ["0.0.0.0/0"]
      oidc_issuer          = "http://keycloak-keycloakx-http.auth.svc.cluster.local:80/realms/infra-test"
      oidc_external_issuer = "http://keycloak.example.com/realms/infra-test"
    }
  }
  expect_failures = [var.kong_gateway]
}

run "ipv6_cidr_is_rejected" {
  command = plan
  variables {
    kong_gateway = {
      subdomain            = "kubecost"
      external_url         = "http://kubecost.example.com"
      allowed_cidrs        = ["2001:db8::1/32"]
      oidc_issuer          = "http://keycloak-keycloakx-http.auth.svc.cluster.local:80/realms/infra-test"
      oidc_external_issuer = "http://keycloak.example.com/realms/infra-test"
    }
  }
  expect_failures = [var.kong_gateway]
}

run "trailing_slash_url_is_rejected" {
  command = plan
  variables {
    kong_gateway = {
      subdomain            = "kubecost"
      external_url         = "http://kubecost.example.com/"
      allowed_cidrs        = ["203.0.113.5/32"]
      oidc_issuer          = "http://keycloak-keycloakx-http.auth.svc.cluster.local:80/realms/infra-test"
      oidc_external_issuer = "http://keycloak.example.com/realms/infra-test"
    }
  }
  expect_failures = [var.kong_gateway]
}
