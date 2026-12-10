locals {
  # subdomain は object の必須フィールドなので、接続を有効にして割り当てを渡し忘れることがない。
  kong_gateway_labels = var.kong_gateway == null ? {} : merge(
    {
      "example.io/kong-gateway" = "true"
      "example.io/subdomain"    = var.kong_gateway.subdomain
    },
    var.kong_gateway.require_auth ? { "example.io/require-auth" = "true" } : {}
  )

  # Helm はリストをマージせず置き換えるため、args に 2 本足すには全体を置き換えるしかない。
  # 先頭 4 本を別ファイルへ書き写すと values.yaml が変わった日に何も壊れないまま黙ってズレる
  # ので、values.yaml から読んで連結する（args の単一ソースは values.yaml）。
  keycloak_base_args = yamldecode(file("${path.module}/../../../charts/keycloak/values.yaml")).args

  # --hostname-strict=false（values.yaml 側）と --hostname は補完関係で両方必要。
  # --hostname-strict=false: クラスタ内から cluster.local で叩くリクエストを弾かない
  # --hostname=<外部URL>:    discovery が返す URL を外部 URL に固定する
  # 未設定だと Keycloak が Host ヘッダーをそのまま使うため、内部 URL で叩いた discovery が
  # 内部 cluster.local URL を返し、ブラウザのリダイレクト先が到達不能になる。トークンの
  # iss クレームも内部 URL になり、外部 issuer を期待するクライアント側の検証が落ちる。
  #
  # --hostname-admin: 管理コンソールは port-forward からのみ開く。HTTPRoute 側でも /admin を
  # ルートしない（keycloak-realms のパス限定）ので二重に塞ぐ。
  # 値を環境から受け取るのは、port-forward 先が環境ごとに違うため（staging 8081 / test 8080）。
  # ここで定数にすると、片方の環境で Admin Console が転送していないポートを指す。
  # ⚠️ HTTPS 化（cert-manager 導入）後はブラウザから直接アクセス可能になる
  keycloak_external_hostname_args = concat(local.keycloak_base_args, [
    "--hostname=${var.keycloak_external_url}",
    "--hostname-admin=${var.admin_console_url}",
  ])
}

resource "kubernetes_namespace" "this" {
  count = var.enabled ? 1 : 0

  metadata {
    name   = "auth"
    labels = local.kong_gateway_labels
  }
}

resource "helm_release" "this" {
  count = var.enabled ? 1 : 0

  name       = "keycloak"
  repository = "https://codecentric.github.io/helm-charts"
  chart      = "keycloakx"
  namespace  = kubernetes_namespace.this[0].metadata[0].name
  version    = var.chart_version

  atomic          = true
  cleanup_on_fail = true
  timeout         = 600

  values = concat(
    [
      file("${path.module}/../../../charts/keycloak/values.yaml"),
      templatefile("${path.module}/../../../charts/keycloak/values-test.yaml", {
        APP_DB_ENDPOINT = var.app_db_address
        APP_DB_PORT     = var.app_db_port
      })
    ],
    [for f in var.extra_values_files : templatefile(f, { KEYCLOAK_EXTERNAL_URL = var.keycloak_external_url })],
    [yamlencode({ podLabels = merge({ app = "keycloak" }, var.pod_labels) })],
    # 外部公開する環境（kong_gateway を渡した環境）だけ hostname を固定する。公開しない
    # 環境（azure/test など）は values.yaml の args のままで hostname を固定しない。
    # 最後に置いて必ず勝たせる（Helm はリストを置き換えるため、効くのは最後の 1 つだけ）。
    var.kong_gateway == null ? [] : [
      yamlencode({ args = local.keycloak_external_hostname_args })
    ]
  )

  lifecycle {
    # kong_gateway を渡す＝外部公開する、なので keycloak_external_url が要る。
    # 空のまま公開すると `--hostname=` という不正な引数で Pod が起動しないか、
    # 起動しても discovery が内部 URL を返してブラウザのリダイレクトが壊れる。
    # 既定値 "" のまま公開設定だけ足す事故を apply 前に止める。
    precondition {
      condition     = var.kong_gateway == null || var.keycloak_external_url != ""
      error_message = "kong_gateway を指定する場合は keycloak_external_url も指定してください（--hostname に使うため空にできません）。"
    }

    # Admin Console の画面は --hostname-admin の URL で組み立てられるため、実際の
    # port-forward 先（および master realm の frontendUrl）と一致していないと開けない
    #。公開設定だけ足して値を渡し忘れると `--hostname-admin=` で Pod が起動
    # しないか、起動しても Admin Console が到達不能な URL を指す。
    precondition {
      condition     = var.kong_gateway == null || var.admin_console_url != ""
      error_message = "kong_gateway を指定する場合は admin_console_url も指定してください（--hostname-admin に使うため空にできません。Admin Console の port-forward 先と一致させること）。"
    }

    # values.yaml から args を読んで連結する形なので、読み取りが空振りしたら落とす。
    # 空リストのまま連結すると `start` が消えた args で Helm が通り、Pod が起動時に
    # 落ちるまで誰も気づかない（plan も helm template も緑）。
    precondition {
      condition     = var.kong_gateway == null || contains(local.keycloak_base_args, "start")
      error_message = "charts/keycloak/values.yaml の args から \"start\" を読み取れませんでした（args の書式変更か、キーの削除）。"
    }
  }

  # namespace は暗黙依存だが意図を明示するため残す。keycloak-secret の作り手（ESO）が揃ってから rolling する。
  depends_on = [kubernetes_namespace.this, kubernetes_manifest.external_secret]
}

# ============================================================
# ExternalSecret: keycloak-secret
# Vault パス secret/{env}/keycloak → K8s Secret keycloak-secret
# ============================================================

resource "kubernetes_manifest" "external_secret" {
  count = var.enabled ? 1 : 0

  manifest = {
    apiVersion = "external-secrets.io/v1"
    kind       = "ExternalSecret"
    metadata = {
      name      = "keycloak-secret"
      namespace = kubernetes_namespace.this[0].metadata[0].name
    }
    spec = {
      refreshInterval = "1h"
      secretStoreRef = {
        kind = "ClusterSecretStore"
        name = var.secret_store_name
      }
      target = {
        name           = "keycloak-secret"
        creationPolicy = "Owner"
        deletionPolicy = "Retain"
      }
      data = [
        { secretKey = "admin-password", remoteRef = { key = "${var.vault_secret_prefix}/keycloak", property = "admin_password" } },
        { secretKey = "db-password", remoteRef = { key = "${var.vault_secret_prefix}/keycloak", property = "db_password" } },
      ]
    }
  }

  depends_on = [kubernetes_namespace.this]

  lifecycle {
    precondition {
      condition     = var.secret_store_ready
      error_message = "secret_store_ready が false です。ESO と vault モジュールの両方が有効になり ClusterSecretStore ${var.secret_store_name} が作成されるまでは Keycloak が起動失敗します。"
    }
  }
}

# ============================================================
# NetworkPolicy: auth namespace
# ============================================================

resource "kubernetes_manifest" "netpol_deny_all" {
  count = var.enabled ? 1 : 0

  manifest = {
    apiVersion = "networking.k8s.io/v1"
    kind       = "NetworkPolicy"
    metadata = {
      name      = "deny-all"
      namespace = kubernetes_namespace.this[0].metadata[0].name
    }
    spec = {
      podSelector = {}
      policyTypes = ["Ingress", "Egress"]
    }
  }

  depends_on = [kubernetes_namespace.this]
}

resource "kubernetes_manifest" "netpol_keycloak_egress" {
  count = var.enabled ? 1 : 0

  manifest = {
    apiVersion = "networking.k8s.io/v1"
    kind       = "NetworkPolicy"
    metadata = {
      name      = "allow-keycloak-egress"
      namespace = kubernetes_namespace.this[0].metadata[0].name
    }
    spec = {
      podSelector = { matchLabels = { "app.kubernetes.io/name" = "keycloakx" } }
      policyTypes = ["Egress"]
      egress = [
        {
          # DNS。宛先を絞らないのは、NodeLocal DNSCache があるクラスタでは同じノード上の
          # node-local-dns が応答し、podSelector も ipBlock も当たらないため。
          ports = [{ port = 53, protocol = "UDP" }, { port = 53, protocol = "TCP" }]
        },
        {
          ports = [{ port = 5432, protocol = "TCP" }]
          to    = [for cidr in var.data_subnet_cidrs : { ipBlock = { cidr = cidr } }]
        },
        {
          ports = [{ port = 7800, protocol = "TCP" }, { port = 57800, protocol = "TCP" }]
          to    = [{ podSelector = { matchLabels = { "app.kubernetes.io/name" = "keycloakx" } } }]
        },
        {
          ports = [{ port = 443, protocol = "TCP" }]
        },
      ]
    }
  }

  depends_on = [kubernetes_namespace.this]
}

resource "kubernetes_manifest" "netpol_allow_kong" {
  count = var.enabled ? 1 : 0

  manifest = {
    apiVersion = "networking.k8s.io/v1"
    kind       = "NetworkPolicy"
    metadata = {
      name      = "allow-kong-to-keycloak"
      namespace = kubernetes_namespace.this[0].metadata[0].name
    }
    spec = {
      podSelector = { matchLabels = { "app.kubernetes.io/name" = "keycloakx" } }
      policyTypes = ["Ingress"]
      ingress = [
        {
          from  = [{ namespaceSelector = { matchLabels = { "kubernetes.io/metadata.name" = "kong" } } }]
          ports = [{ port = 8080, protocol = "TCP" }]
        },
        {
          from  = [{ namespaceSelector = { matchLabels = { "kubernetes.io/metadata.name" = "monitoring" } } }]
          ports = [{ port = 8080, protocol = "TCP" }]
        },
      ]
    }
  }

  depends_on = [kubernetes_namespace.this]
}

resource "kubernetes_manifest" "netpol_keycloak_cluster" {
  count = var.enabled ? 1 : 0

  manifest = {
    apiVersion = "networking.k8s.io/v1"
    kind       = "NetworkPolicy"
    metadata = {
      name      = "allow-keycloak-cluster"
      namespace = kubernetes_namespace.this[0].metadata[0].name
    }
    spec = {
      podSelector = { matchLabels = { "app.kubernetes.io/name" = "keycloakx" } }
      policyTypes = ["Ingress"]
      ingress = [
        {
          from  = [{ podSelector = { matchLabels = { "app.kubernetes.io/name" = "keycloakx" } } }]
          ports = [{ port = 7800, protocol = "TCP" }, { port = 57800, protocol = "TCP" }]
        },
      ]
    }
  }

  depends_on = [kubernetes_namespace.this]
}

resource "kubernetes_role" "keycloak_kubeping" {
  count = var.enabled ? 1 : 0

  metadata {
    name      = "keycloak-kubeping"
    namespace = kubernetes_namespace.this[0].metadata[0].name
  }

  rule {
    api_groups = [""]
    resources  = ["pods"]
    verbs      = ["get", "list"]
  }
}

resource "kubernetes_role_binding" "keycloak_kubeping" {
  count = var.enabled ? 1 : 0

  metadata {
    name      = "keycloak-kubeping"
    namespace = kubernetes_namespace.this[0].metadata[0].name
  }

  subject {
    kind      = "ServiceAccount"
    name      = "keycloak-keycloakx"
    namespace = kubernetes_namespace.this[0].metadata[0].name
  }

  role_ref {
    api_group = "rbac.authorization.k8s.io"
    kind      = "Role"
    name      = kubernetes_role.keycloak_kubeping[0].metadata[0].name
  }
}

# ============================================================
# NetworkPolicy: OIDC クライアントからの backchannel
# ============================================================
#
# アプリが自分で OIDC を話す構成（Kong の openid-connect plugin ではなく
# アプリ本体が Relying Party になる形）では、アプリの Pod が discovery /
# token / JWKS を **クラスタ内から直接** 叩く。auth namespace は deny-all
# なので、そのままでは塞がる（許可済みは kong と monitoring だけ）。
#
# 外部 URL 経由にしないのは、NLB のヘアピン（Pod → 自クラスタの
# internet-facing NLB）が通らないため。Kong の openid-connect plugin も
# 同じ理由で token_endpoint / jwks_endpoint を内部 URL に上書きしている。
#
# 空リスト（既定）なら何も開かない。開けるのは呼び出し側が明示した
# namespace だけで、Pod 単位ではなく namespace 単位で許可する。
resource "kubernetes_manifest" "netpol_allow_oidc_clients" {
  count = var.enabled && length(var.oidc_client_namespaces) > 0 ? 1 : 0

  manifest = {
    apiVersion = "networking.k8s.io/v1"
    kind       = "NetworkPolicy"
    metadata = {
      name      = "allow-oidc-clients-to-keycloak"
      namespace = kubernetes_namespace.this[0].metadata[0].name
    }
    spec = {
      podSelector = { matchLabels = { "app.kubernetes.io/name" = "keycloakx" } }
      policyTypes = ["Ingress"]
      ingress = [
        {
          from = [
            for ns in var.oidc_client_namespaces : {
              namespaceSelector = { matchLabels = { "kubernetes.io/metadata.name" = ns } }
            }
          ]
          ports = [{ port = 8080, protocol = "TCP" }]
        },
      ]
    }
  }

  depends_on = [kubernetes_namespace.this]
}

# ============================================================
# HTTPRoute: keycloak-realms
# ============================================================
#
# ArgoCD がある環境（staging）はマニフェストを ArgoCD が持つ。test には
# ArgoCD が無く CI 直デプロイなので、apps.tf と同じ規約で Terraform が作る。
# 二重所有を避けるため、既定は false で明示的に渡した環境だけが作る。
#
# ⚠️ 公開するのは /realms/<realm>（認可・トークン・JWKS・login-actions）と
#    /resources（ログイン画面のテーマ静的アセット）だけ。**管理コンソール
#    (/admin) はルートしない。** local.keycloak_external_hostname_args の
#    --hostname-admin（port-forward 先）と合わせて二重に塞ぐ。
#
# 認証プラグインの注釈は付けない。Keycloak 自身が IdP なので、ここに認証を
# 掛けるとログイン画面に到達するために既にログインが要る、という循環になる。
#
# hostnames は書かない。namespace ラベル example.io/subdomain から Kyverno の
# MutatingPolicy inject-httproute-hostname が注入する。ここに書くと
# 注入値と食い違ったときに restrict-httproute-hostname が拒否する。
resource "kubernetes_manifest" "httproute_realms" {
  count = var.enabled && var.manage_httproute ? 1 : 0

  manifest = {
    apiVersion = "gateway.networking.k8s.io/v1"
    kind       = "HTTPRoute"
    metadata = {
      name      = "keycloak-realms"
      namespace = kubernetes_namespace.this[0].metadata[0].name
    }
    spec = {
      parentRefs = [{ name = "kong", namespace = "kong" }]
      rules = [
        {
          matches = [
            { path = { type = "PathPrefix", value = "/realms/${var.realm_name}" } },
            { path = { type = "PathPrefix", value = "/resources" } },
          ]
          backendRefs = [{ name = "keycloak-keycloakx-http", port = 80 }]
        },
      ]
    }
  }

  lifecycle {
    # realm 名が空だと /realms/ を PathPrefix でルートしてしまい、realm を問わず
    # 全 realm が外部に出る。既定値 "" のまま manage_httproute だけ有効にする
    # 事故を apply 前に止める。
    precondition {
      condition     = var.realm_name != ""
      error_message = "manage_httproute = true のときは realm_name が必須です（/realms/<realm_name> のパス限定に使うため空にできません）。"
    }
  }

  depends_on = [kubernetes_namespace.this, helm_release.this]
}
