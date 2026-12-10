# UI を Kong + Keycloak で公開する（第2段）。var.kong_gateway が null なら何も作らない。
# 認証も認可も Kong の openid-connect で完結させる（kubecost 自身の OIDC は enterprise キーが要る）。
#
#   ブラウザ → ip-restriction → openid-connect（Keycloak へリダイレクト、roles_required）→ frontend
#
# この ns の書き手は Terraform だけなので、KongPlugin は KongClusterPlugin ではなく ns 内の KongPlugin にする
# （許可 CIDR がクラスタ全体で 1 つになり、将来のアプリと共有してしまうため）。

locals {
  exposed = var.enabled && var.kong_gateway != null

  # Kyverno の MutatingPolicy / ValidatingPolicy がこの ns のラベルを見る。
  kong_gateway_labels = var.kong_gateway == null ? {} : {
    "example.io/kong-gateway"           = "true"
    "example.io/subdomain"              = var.kong_gateway.subdomain
    "example.io/require-auth"           = "true"
    "example.io/require-ip-restriction" = "true"
  }

  # require-httproute-auth-plugin は注釈の名前に oidc を含むことを見る。
  oidc_plugin_name = "oidc-kubecost"
  # require-httproute-ip-restriction は注釈の要素と完全一致で見る。変えない。
  ip_restriction_plugin_name = "ip-restriction"
  deny_plugin_name           = "deny-kubecost-alerts"

  # KGO は konghq.com/secret ラベルのある Secret しか取り込まない（Gateway の TLS Secret で実害が出た）。
  # KIC 側も secret-label-selector が有効な構成では同じになるので付けておく（GCP test の KIC で要るかは未実測）。
  kic_secret_labels = { "konghq.com/secret" = "true" }

  oidc_client_secret_name  = "kubecost-oidc-client"
  oidc_session_secret_name = "kubecost-oidc-session"

  # chart の Service 名。release 名 "kubecost" 由来（postrender の対象名と同じ前提）。
  frontend_service = "kubecost-frontend"
  frontend_port    = 9090

  plugins_annotation = "${local.oidc_plugin_name},${local.ip_restriction_plugin_name}"
}

resource "terraform_data" "kong_gateway_guard" {
  count = local.exposed ? 1 : 0

  lifecycle {
    precondition {
      condition     = var.secret_store_ready
      error_message = "kong_gateway を渡していますが secret_store_ready が false です。ESO と vault モジュールの両方が有効になり ClusterSecretStore が作成されるまでは、Kong が client_secret を読めず全員のログインが失敗します。"
    }

    precondition {
      condition     = var.secret_store_name != "" && var.vault_secret_prefix != ""
      error_message = "kong_gateway を渡すときは secret_store_name と vault_secret_prefix が必須です（空だと ExternalSecret が Vault のパスを解決できません）。"
    }
  }
}

# ============================================================
# Secret（ESO）
# ============================================================
#
# KongPlugin の configPatches は Secret の値を JSON として config に足すため、値は JSON で書く
# （`"abc"` や `["abc"]`。素の文字列は KIC の admission に拒否される。minikube 実測）。
# client_id / client_secret は Vault の secret/<prefix>/kong-oidc-kubecost。auth ns の同じ値は
# keycloak-config-cli が Keycloak 側の client の secret にする。
# この ns では chart の kubecost SA（aggregator が token 付きで使う）が Secret を CRUD でき、CI の plan_refresh SA も
# Secret を list できるため、どちらもこの 2 つの Secret を読める（client は直接グラント・service account とも無効）。
# Konnect へも送られる: KIC は configPatches を解決した後の config を Konnect にミラーし、送信前のサニタイズは
# 証明書の鍵・Consumer の認証情報・ライセンスだけでプラグインは素通し（KGO 2.2.0 同梱 KIC の SanitizedCopy）。

resource "kubernetes_manifest" "oidc_client_secret" {
  count = local.exposed ? 1 : 0

  manifest = {
    apiVersion = "external-secrets.io/v1"
    kind       = "ExternalSecret"
    metadata = {
      name      = "kubecost-oidc-client"
      namespace = kubernetes_namespace.this[0].metadata[0].name
    }
    spec = {
      refreshInterval = "1h"
      secretStoreRef = {
        kind = "ClusterSecretStore"
        name = var.secret_store_name
      }
      target = {
        name           = local.oidc_client_secret_name
        creationPolicy = "Owner"
        deletionPolicy = "Retain"
        template = {
          metadata = { labels = local.kic_secret_labels }
          data = {
            "client-id"     = "[{{ .client_id | toJson }}]"
            "client-secret" = "[{{ .client_secret | toJson }}]"
          }
        }
      }
      data = [
        { secretKey = "client_id", remoteRef = { key = "${var.vault_secret_prefix}/kong-oidc-kubecost", property = "client_id" } },
        { secretKey = "client_secret", remoteRef = { key = "${var.vault_secret_prefix}/kong-oidc-kubecost", property = "client_secret" } },
      ]
    }
  }

  # Vault 未投入・権限不足をここで止める（Kong のログイン失敗ではなく、原因のリソースで落とす）。
  wait {
    condition {
      type   = "Ready"
      status = "True"
    }
  }

  timeouts {
    create = "3m"
    update = "3m"
  }

  depends_on = [terraform_data.kong_gateway_guard]
}

# session_secret は Vault に置かない。Kong の DataPlane が複数あっても Cookie を検証し合えるように
# 固定値が要るだけで、Keycloak 側と突き合わせる値ではないため、ESO の Password generator で 1 回だけ作る。
# refreshPolicy: CreatedOnce で、Secret を消すか、この ExternalSecret が作り直される（kong_gateway を null に戻して
# 再度渡す等）まで値は変わらない。変わると全員が再ログインになる。
# 同じ理由で、この ExternalSecret の template を変えても既存の Secret には反映されない（反映するなら Secret を消す）。
resource "kubernetes_manifest" "oidc_session_generator" {
  count = local.exposed ? 1 : 0

  manifest = {
    apiVersion = "generators.external-secrets.io/v1alpha1"
    kind       = "Password"
    metadata = {
      name      = local.oidc_session_secret_name
      namespace = kubernetes_namespace.this[0].metadata[0].name
    }
    spec = {
      length      = 48
      digits      = 8
      symbols     = 0
      noUpper     = false
      allowRepeat = true
    }
  }
}

resource "kubernetes_manifest" "oidc_session_secret" {
  count = local.exposed ? 1 : 0

  manifest = {
    apiVersion = "external-secrets.io/v1"
    kind       = "ExternalSecret"
    metadata = {
      name      = "kubecost-oidc-session"
      namespace = kubernetes_namespace.this[0].metadata[0].name
    }
    spec = {
      refreshPolicy = "CreatedOnce"
      target = {
        name           = local.oidc_session_secret_name
        creationPolicy = "Owner"
        deletionPolicy = "Retain"
        template = {
          metadata = { labels = local.kic_secret_labels }
          data = {
            "session-secret" = "{{ .password | toJson }}"
          }
        }
      }
      dataFrom = [
        {
          sourceRef = {
            generatorRef = {
              apiVersion = "generators.external-secrets.io/v1alpha1"
              kind       = "Password"
              name       = local.oidc_session_secret_name
            }
          }
        },
      ]
    }
  }

  wait {
    condition {
      type   = "Ready"
      status = "True"
    }
  }

  timeouts {
    create = "3m"
    update = "3m"
  }

  depends_on = [kubernetes_manifest.oidc_session_generator]
}

# ============================================================
# KongPlugin
# ============================================================

resource "kubernetes_manifest" "oidc_plugin" {
  count = local.exposed ? 1 : 0

  manifest = {
    apiVersion = "configuration.konghq.com/v1"
    kind       = "KongPlugin"
    metadata = {
      name      = local.oidc_plugin_name
      namespace = kubernetes_namespace.this[0].metadata[0].name
      labels = {
        "konghq.com/skip-validation" = "true"
      }
    }
    plugin = "openid-connect"
    config = {
      issuer = var.kong_gateway.oidc_issuer
      # discovery が返す endpoint は Keycloak の --hostname（外部 URL）に固定される。Kong Pod から外部 URL へは
      # LB のヘアピンになり届かないことがあるので、server-to-server の 2 本は cluster 内 URL で上書きする
      # （staging の oidc-grafana.yaml と同じ。jwks の正しいキーは jwks_endpoint）。
      token_endpoint = "${var.kong_gateway.oidc_issuer}/protocol/openid-connect/token"
      jwks_endpoint  = "${var.kong_gateway.oidc_issuer}/protocol/openid-connect/certs"
      # client_id / client_secret / session_secret は configPatches で Secret から足す（値は Konnect へも平文で送られる。上の Secret 節）。

      # password は入れない（ブラウザのログインと session だけ）。
      auth_methods = ["authorization_code", "session"]
      client_auth  = ["client_secret_basic"]
      # Keycloak の client は PKCE（S256）を必須にしている。discovery の code_challenge_methods_supported に頼らない。
      require_proof_key_for_code_exchange = true

      redirect_uri = ["${var.kong_gateway.external_url}/"]

      # トークンの宛先を明示し、別の client 宛てのトークンを通さない。client に audience マッパーが要る。
      audience_required = [var.oidc_client_id]
      # roles_claim の既定は ["roles"] だが Keycloak のトークンにその項目は無い。client ロールは
      # resource_access.<client>.roles にある。書き忘れると管理者も含めて全員 403 になる。
      roles_claim    = ["resource_access", var.oidc_client_id, "roles"]
      roles_required = [var.admin_role]

      # token の iss は外部 URL になるため、issuer（cluster 内 URL）との不一致を許容し、外部 URL を許可する。
      verify_parameters = false
      issuers_allowed   = [var.kong_gateway.oidc_external_issuer]

      # test は HTTP のため Secure を付けない（ip-restriction で送信元を絞ることで受け入れている。
      # authorization はログイン往復中の state / nonce / PKCE verifier の Cookie。未指定時の Secure の決まり方が
      # session（X-Forwarded-Proto を見る）と違う（kong-gateway 3.14 の handler で確認）ので、既定に任せず両方固定する。
      session_cookie_secure          = false
      session_cookie_http_only       = true
      session_cookie_same_site       = "Lax"
      authorization_cookie_secure    = false
      authorization_cookie_http_only = true
      authorization_cookie_same_site = "Lax"
      # Keycloak のログアウトは Kong に届かない（Back-Channel Logout は入れない）。
      # Cookie の寿命で上限を決める。無操作 30 分・最長 8 時間。
      session_idling_timeout   = 1800
      session_absolute_timeout = 28800

      # 未設定だと KIC → Konnect の config ミラーが失敗する。referenceable ではないので Vault 参照は解決されず
      # リテラルが salt になる。token endpoint 応答のキャッシュキー用の salt で、認証情報ではない。
      # 値は例。使うときは `openssl rand -base64 16` で作り直す。
      cache_tokens_salt = "wLmaGrxAbsfqE0SWnrE1hw==" # gitleaks:allow
    }
    configPatches = [
      { path = "/client_id", valueFrom = { secretKeyRef = { name = local.oidc_client_secret_name, key = "client-id" } } },
      { path = "/client_secret", valueFrom = { secretKeyRef = { name = local.oidc_client_secret_name, key = "client-secret" } } },
      { path = "/session_secret", valueFrom = { secretKeyRef = { name = local.oidc_session_secret_name, key = "session-secret" } } },
    ]
  }

  depends_on = [kubernetes_manifest.oidc_client_secret, kubernetes_manifest.oidc_session_secret]
}

resource "kubernetes_manifest" "ip_restriction_plugin" {
  count = local.exposed ? 1 : 0

  manifest = {
    apiVersion = "configuration.konghq.com/v1"
    kind       = "KongPlugin"
    metadata = {
      name      = local.ip_restriction_plugin_name
      namespace = kubernetes_namespace.this[0].metadata[0].name
    }
    plugin = "ip-restriction"
    # priority は openid-connect（1050）が ip-restriction（990）より高く、既定では認証が先に動く。そのままだと許可外の
    # IP でも Keycloak へのリダイレクトとセッション発行まで進む（HTTP なので Cookie が平文で出る）ため、先に動かす。
    # Enterprise の dynamic plugin ordering。
    ordering = {
      before = { access = ["openid-connect"] }
    }
    config = {
      # list(string) のまま渡すと apply 後に "Provider produced inconsistent result" で落ちる
      # （config は型が決まっていない領域で、tuple で返ってくるため。minikube 実測）。for 式で tuple にする。
      allow   = [for c in var.kong_gateway.allowed_cidrs : c]
      status  = 403
      message = "Forbidden"
    }
  }
}

# aggregator の API /v3/alerts/global/{slack,configs} は Slack webhook を平文で返す。frontend の nginx は
# /model/ 配下を丸ごと aggregator に中継するので、UI を開ける人は全員この API を呼べてしまう。
resource "kubernetes_manifest" "deny_alerts_plugin" {
  count = local.exposed ? 1 : 0

  manifest = {
    apiVersion = "configuration.konghq.com/v1"
    kind       = "KongPlugin"
    metadata = {
      name      = local.deny_plugin_name
      namespace = kubernetes_namespace.this[0].metadata[0].name
    }
    plugin = "request-termination"
    config = {
      status_code = 403
      message     = "Forbidden"
    }
  }
}

# ============================================================
# HTTPRoute
# ============================================================
#
# hostnames は書かない。namespace ラベル example.io/subdomain から Kyverno の inject-httproute-hostname が
# 注入する（書くと注入値と食い違ったときに restrict-httproute-hostname が拒否する）。

resource "kubernetes_manifest" "httproute" {
  count = local.exposed ? 1 : 0

  manifest = {
    apiVersion = "gateway.networking.k8s.io/v1"
    kind       = "HTTPRoute"
    metadata = {
      name      = "kubecost"
      namespace = kubernetes_namespace.this[0].metadata[0].name
      annotations = {
        "konghq.com/plugins" = local.plugins_annotation
      }
    }
    spec = {
      parentRefs = [{ name = "kong", namespace = var.kong_gateway.gateway_namespace }]
      rules = [
        {
          matches     = [{ path = { type = "PathPrefix", value = "/" } }]
          backendRefs = [{ name = local.frontend_service, port = local.frontend_port }]
        },
      ]
    }
  }

  depends_on = [kubernetes_manifest.oidc_plugin, kubernetes_manifest.ip_restriction_plugin]
}

# /model/v3/alerts 配下を 403 にする。より長いパスが優先されるので本体のルートより先に当たる。
# 正規表現の match が無いと /model%2Fv3/alerts/global/slack ですり抜ける（Kong は %2F をデコードせずに照合し、
# frontend の nginx がデコードして aggregator に渡すため。minikube 実測）。
# Kyverno の認証必須ガードレールに合わせて、このルートにも openid-connect と ip-restriction を付ける。
resource "kubernetes_manifest" "httproute_deny_alerts" {
  count = local.exposed ? 1 : 0

  manifest = {
    apiVersion = "gateway.networking.k8s.io/v1"
    kind       = "HTTPRoute"
    metadata = {
      name      = "kubecost-deny-alerts"
      namespace = kubernetes_namespace.this[0].metadata[0].name
      annotations = {
        "konghq.com/plugins" = "${local.plugins_annotation},${local.deny_plugin_name}"
      }
    }
    spec = {
      parentRefs = [{ name = "kong", namespace = var.kong_gateway.gateway_namespace }]
      rules = [
        {
          matches = [
            { path = { type = "PathPrefix", value = "/model/v3/alerts" } },
            { path = { type = "RegularExpression", value = "/.*%2[Ff].*" } },
          ]
          backendRefs = [{ name = local.frontend_service, port = local.frontend_port }]
        },
      ]
    }
  }

  depends_on = [kubernetes_manifest.oidc_plugin, kubernetes_manifest.ip_restriction_plugin, kubernetes_manifest.deny_alerts_plugin]
}

# kong ns から frontend だけに届かせる。aggregator には届かせない（Slack webhook を返す API の持ち主）。
# frontend の nginx が /model/ を aggregator へ中継するのは Pod 間通信（同じ ns の許可）なので影響しない。
# kong ns の Pod は DataPlane と operator だけなので、Pod の絞り込みは ns 単位にしている。
# egress は書かない: GKE Dataplane V2 + NodeLocal DNSCache では DNS の許可を podSelector / ipBlock で書けず、
# kubecost の外向き通信（K8s API・料金 API）を止めるリスクのほうが大きい。
resource "kubernetes_network_policy" "ingress_kong_frontend" {
  count = local.exposed ? 1 : 0

  metadata {
    name      = "kubecost-ingress-kong-frontend"
    namespace = kubernetes_namespace.this[0].metadata[0].name
  }

  spec {
    pod_selector {
      match_labels = {
        "app.kubernetes.io/name"     = "frontend"
        "app.kubernetes.io/instance" = "kubecost"
      }
    }
    policy_types = ["Ingress"]

    ingress {
      from {
        namespace_selector {
          match_labels = {
            "kubernetes.io/metadata.name" = var.kong_gateway.gateway_namespace
          }
        }
      }
      ports {
        port     = tostring(local.frontend_port)
        protocol = "TCP"
      }
    }
  }
}
