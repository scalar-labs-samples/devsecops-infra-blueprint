locals {
  namespace = "scalardb-analytics"

  env_values_file = var.env_values_override != null ? var.env_values_override.path : "${path.module}/../../../charts/scalardb-analytics/values-${var.environment}.yaml"

  # env_values_is_template = false のファイルは接続先を直書きし $${env:...} のエスケープも
  # 無いので、templatefile() を通すとエラーになる。
  # env_values_override.template_vars は既定の2変数に足す。2変数と同名の template_vars は
  # variable の validation が止めるので、merge の順序で黙って上書きされることはない。
  env_values = var.env_values_is_template ? templatefile(local.env_values_file, merge(
    var.env_values_override != null ? var.env_values_override.template_vars : {},
    {
      ANALYTICS_DB_ENDPOINT = var.analytics_catalog_db_address
      ANALYTICS_DB_PORT     = var.analytics_catalog_db_port
    }
  )) : file(local.env_values_file)
}

# ============================================================
# Namespace
# ============================================================

resource "kubernetes_namespace" "this" {
  count = var.enabled ? 1 : 0

  metadata {
    name = local.namespace
    # ノードプールのラベル。Kyverno が nodeSelector / toleration を注入する。
    labels = var.node_pool == null ? {} : { "example.io/node-pool" = var.node_pool }
  }
}

# ============================================================
# ServiceAccount
# scalardb-analytics-server チャートは SA を自分で作らない
# （values.serviceAccount.serviceAccountName は既存 SA の名前を指定するだけ）
# IRSA アノテーション付きで事前に作成する必要がある
# ============================================================

resource "kubernetes_service_account" "this" {
  count = var.enabled ? 1 : 0

  metadata {
    name        = "scalardb-analytics-server"
    namespace   = kubernetes_namespace.this[0].metadata[0].name
    annotations = var.service_account_annotations
  }

  depends_on = [kubernetes_namespace.this]
}

# ============================================================
# RDS CA 証明書 ConfigMap
# JDBC ドライバが起動時に /home/scalardb/.postgresql/root.crt の存在チェックをするため必要。
# Catalog DB は NonValidatingFactory で CA 検証をスキップするが、ファイルが存在しないと
# 接続エラーになるため CA バンドルをマウントする。URL は呼び出し元が組み立てて渡す。
# ============================================================

locals {
  rds_ca_bundle_enabled = var.enabled && var.rds_ca_bundle_url != null
}

data "http" "rds_ca_bundle" {
  count = local.rds_ca_bundle_enabled ? 1 : 0

  url                = var.rds_ca_bundle_url
  request_timeout_ms = 10000

  retry {
    attempts = 2
  }
}

resource "kubernetes_config_map" "rds_ca_cert" {
  count = local.rds_ca_bundle_enabled ? 1 : 0

  metadata {
    name      = "rds-ca-cert"
    namespace = kubernetes_namespace.this[0].metadata[0].name
  }

  data = {
    "root.crt" = data.http.rds_ca_bundle[0].response_body
  }

  depends_on = [kubernetes_namespace.this]
}

# ============================================================
# Helm Release
# ============================================================

resource "helm_release" "this" {
  count = var.enabled ? 1 : 0

  name       = "scalardb-analytics-server"
  repository = "https://scalar-labs.github.io/helm-charts"
  chart      = "scalardb-analytics-server"
  namespace  = kubernetes_namespace.this[0].metadata[0].name
  version    = var.chart_version

  atomic          = true
  cleanup_on_fail = true
  timeout         = 1200

  values = concat(
    [
      file("${path.module}/../../../charts/scalardb-analytics/values.yaml"),
      local.env_values
    ],
    [for f in var.extra_values_files : file(f)],
    [yamlencode({ scalarDbAnalyticsServer = { podLabels = merge({ app = "scalardb-analytics-server" }, var.pod_labels) } })]
  )

  depends_on = [kubernetes_namespace.this, kubernetes_service_account.this, kubernetes_config_map.rds_ca_cert]
}

# ============================================================
# クラスタ外向け Service（EMR・Dataproc などからのアクセス用）
# ClusterIP サービス（Helm 管理）はそのまま維持し、クラスタの外からのアクセス専用に
# 別の Service を追加する。形は var.external_service で決まる。
#   - NodePort（既定。AWS）: NodePort 範囲 (30000-32767) の制約から nodePort: 31051 / 31052 を使う
#   - LoadBalancer（GCP の内部 LB）: 予約済みの IP（load_balancer_ip）を使う。node_port は自動採番
# リソース名 analytics_nodeport は NodePort 時代のまま残している。変えると既存環境で
# destroy / create になる（moved を書いても plan が変更ありになる。-detailed-exitcode = 2）ため。
# ============================================================

locals {
  external_service_is_nodeport = var.external_service.type == "NodePort"

  # NodePort のときは従来の名前のまま（Service 名を変えると接続先が変わる）。
  external_service_name = local.external_service_is_nodeport ? "scalardb-analytics-server-nodeport" : "scalardb-analytics-server-external"
}

resource "kubernetes_service" "analytics_nodeport" {
  count = var.enabled ? 1 : 0

  metadata {
    name        = local.external_service_name
    namespace   = kubernetes_namespace.this[0].metadata[0].name
    annotations = length(var.external_service.annotations) == 0 ? null : var.external_service.annotations
  }

  spec {
    type = var.external_service.type

    selector = {
      "app.kubernetes.io/instance" = "scalardb-analytics-server"
      "app.kubernetes.io/name"     = "scalardb-analytics-server"
    }

    load_balancer_ip            = var.external_service.load_balancer_ip
    load_balancer_source_ranges = length(var.external_service.load_balancer_source_ranges) == 0 ? null : toset(var.external_service.load_balancer_source_ranges)
    external_traffic_policy     = var.external_service.external_traffic_policy

    port {
      name        = "grpc"
      port        = 11051
      target_port = 11051
      node_port   = local.external_service_is_nodeport ? 31051 : null
      protocol    = "TCP"
    }

    port {
      name        = "metering"
      port        = 11052
      target_port = 11052
      node_port   = local.external_service_is_nodeport ? 31052 : null
      protocol    = "TCP"
    }
  }

  depends_on = [helm_release.this]

  lifecycle {
    # IP が null / 空のまま LoadBalancer を作ると、GCP が一時 IP を割り当てて Dataproc に渡した
    # 予約 IP と食い違う。plan で止める（infra 層の予約が無いまま有効化された場合に当たる）。
    precondition {
      condition     = local.external_service_is_nodeport || try(trimspace(var.external_service.load_balancer_ip), "") != ""
      error_message = "external_service.type = LoadBalancer には load_balancer_ip が必要です。infra 層が予約した IP（scalardb_analytics_enabled = true で apply 済みか）を確認してください。"
    }
  }
}

# ============================================================
# ExternalSecret: scalardb-analytics-server-secret
# Vault パス secret/{env}/scalardb-analytics + secret/{env}/scalardb → K8s Secret
# metering の2キーだけ metering_remote_secret_key で別ストアに向けられる
# ============================================================

locals {
  metering_uses_cloud_store = var.metering_remote_secret_key != null

  # cloud store を使わない環境のフォールバック。remoteRef のキー指定は eso-policy の許可パスと一致させる必要があり、
  # 文字列で突き合わせるため、三項演算子の中に
  # 畳み込まず独立した local に置く（畳み込むとこの参照が検査から静かに漏れる）。
  # この local 名は、`key = "${var.vault_secret_prefix}/..."` の形で書かれたキー指定を
  # 文字列で拾う前提で、末尾を "key" にしている。改名するときは、突き合わせの側も直すこと。
  metering_vault_key = "${var.vault_secret_prefix}/scalardb-analytics-metering"

  metering_store_name = local.metering_uses_cloud_store ? var.cloud_secret_store_name : var.secret_store_name
  metering_secret_key = local.metering_uses_cloud_store ? var.metering_remote_secret_key : local.metering_vault_key
}

locals {
  # 1 グループ = secret_keys の 1 キー。エントリは書き写しではなくリテラルのまま残す
  # （remoteRef.key の文字列を eso-policy と突き合わせやすくするため）。
  # 並び順を変えると ExternalSecret の data が差分になる。
  external_secret_groups = [
    {
      group = "catalog_db"
      data = [
        { secretKey = "SCALAR_DB_ANALYTICS_SERVER_DB_USERNAME", remoteRef = { key = "${var.vault_secret_prefix}/scalardb-analytics", property = "db_username" } },
        { secretKey = "SCALAR_DB_ANALYTICS_SERVER_DB_PASSWORD", remoteRef = { key = "${var.vault_secret_prefix}/scalardb-analytics", property = "db_password" } },
      ]
    },
    {
      group = "license"
      data = [
        { secretKey = "SCALAR_DB_ANALYTICS_SERVER_LICENSING_LICENSE_KEY", remoteRef = { key = "${var.vault_secret_prefix}/scalardb-analytics", property = "license_key" } },
        { secretKey = "SCALAR_DB_ANALYTICS_SERVER_LICENSING_LICENSE_CHECK_CERT_PEM", remoteRef = { key = "${var.vault_secret_prefix}/scalardb-analytics", property = "license_check_cert_pem" } },
      ]
    },
    {
      # ScalarDB（app-db）の所有者ロール。chart は Secret を envFrom で読むため Pod の環境変数に入るが、
      # properties はどの環境でも参照していない。使わない環境は secret_keys から外す。
      group = "app_db"
      data = [
        { secretKey = "SCALARDB_DB_USERNAME", remoteRef = { key = "${var.vault_secret_prefix}/scalardb", property = "db_username" } },
        { secretKey = "SCALARDB_DB_PASSWORD", remoteRef = { key = "${var.vault_secret_prefix}/scalardb", property = "db_password" } },
      ]
    },
    {
      # metering の2キーだけ別ストアから読めるようにする。
      # metering_remote_secret_key が渡された環境（AWS）は sourceRef.storeRef で
      # cloud-secrets（Secrets Manager）に向き、渡されない環境は spec.secretStoreRef と
      # 同じ Vault を明示指定する。どちらも同じ構造にしているのは、条件式の両辺で
      # object 型が食い違うと Terraform が型を統一できずエラーになるため。
      # store 混在が ESO v2.3.0 で成立することは minikube で実測済み。
      # Workload Identity で書く環境（GCP）はキー自体が無いので secret_keys から外す。
      group = "metering"
      data = [
        {
          secretKey = "SCALAR_DB_ANALYTICS_SERVER_METERING_STORAGE_ACCESS_KEY_ID"
          sourceRef = { storeRef = { kind = "ClusterSecretStore", name = local.metering_store_name } }
          remoteRef = { key = local.metering_secret_key, property = "metering_access_key_id" }
        },
        {
          secretKey = "SCALAR_DB_ANALYTICS_SERVER_METERING_STORAGE_SECRET_ACCESS_KEY"
          sourceRef = { storeRef = { kind = "ClusterSecretStore", name = local.metering_store_name } }
          remoteRef = { key = local.metering_secret_key, property = "metering_secret_access_key" }
        },
      ]
    },
  ]

  external_secret_data = flatten([for g in local.external_secret_groups : g.data if contains(var.secret_keys, g.group)])
}

resource "kubernetes_manifest" "external_secret" {
  count = var.enabled ? 1 : 0

  manifest = {
    apiVersion = "external-secrets.io/v1"
    kind       = "ExternalSecret"
    metadata = {
      name      = "scalardb-analytics-server-secret"
      namespace = kubernetes_namespace.this[0].metadata[0].name
    }
    spec = {
      refreshInterval = "1h"
      secretStoreRef = {
        kind = "ClusterSecretStore"
        name = var.secret_store_name
      }
      target = {
        name           = "scalardb-analytics-server-secret"
        creationPolicy = "Owner"
        deletionPolicy = "Retain"
      }
      data = local.external_secret_data
    }
  }

  depends_on = [kubernetes_namespace.this]

  lifecycle {
    precondition {
      condition     = var.secret_store_ready
      error_message = "secret_store_ready が false です。ESO と vault モジュールの両方が有効になり ClusterSecretStore ${var.secret_store_name} が作成されるまでは ScalarDB Analytics Server が起動失敗します。"
    }
    precondition {
      condition     = var.metering_remote_secret_key == null || var.cloud_secret_store_ready
      error_message = "metering_remote_secret_key が指定されていますが cloud_secret_store_ready が false です。ESO と ESO 用 IRSA ロールの両方が有効になり ClusterSecretStore ${var.cloud_secret_store_name} が作成されるまでは metering の認証情報が解決できず ScalarDB Analytics Server が起動失敗します。"
    }
  }
}

# ============================================================
# NetworkPolicy: scalardb-analytics namespace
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

resource "kubernetes_manifest" "netpol_analytics_egress" {
  count = var.enabled ? 1 : 0

  manifest = {
    apiVersion = "networking.k8s.io/v1"
    kind       = "NetworkPolicy"
    metadata = {
      name      = "allow-analytics-egress"
      namespace = kubernetes_namespace.this[0].metadata[0].name
    }
    spec = {
      podSelector = { matchLabels = { "app.kubernetes.io/name" = "scalardb-analytics-server" } }
      policyTypes = ["Egress"]
      egress = concat([
        {
          # DNS。宛先を絞らないのは、NodeLocal DNSCache があるクラスタでは同じノード上の
          # node-local-dns が応答し、podSelector も ipBlock も当たらないため。
          ports = [{ port = 53, protocol = "UDP" }, { port = 53, protocol = "TCP" }]
        },
        {
          ports = [{ port = 5432, protocol = "TCP" }]
          to    = [for cidr in var.data_subnet_cidrs : { ipBlock = { cidr = cidr } }]
        },
        { ports = [{ port = 443, protocol = "TCP" }] },
        ], var.metadata_server_egress == null ? [] : [
        {
          # Workload Identity のトークン取得先（GCP）。443 の規則とは別に、メタデータサーバーは 80 番で来る。
          ports = [{ port = var.metadata_server_egress.port, protocol = "TCP" }]
          to    = [{ ipBlock = { cidr = var.metadata_server_egress.cidr } }]
        },
      ])
    }
  }

  depends_on = [kubernetes_namespace.this]

  lifecycle {
    # to = [] は「どこへでも」に退化する（NetworkPolicy の仕様）。空のまま 5432 の許可を作ると
    # カタログ DB への egress を絞ったつもりで全宛先に開く。
    precondition {
      condition     = length(var.data_subnet_cidrs) > 0
      error_message = "data_subnet_cidrs が空です。空のままだと 5432 の egress が全宛先への許可になります。データサブネットの CIDR を渡してください。"
    }
  }
}

resource "kubernetes_manifest" "netpol_allow_app" {
  count = var.enabled ? 1 : 0

  manifest = {
    apiVersion = "networking.k8s.io/v1"
    kind       = "NetworkPolicy"
    metadata = {
      name      = "allow-app-to-analytics"
      namespace = kubernetes_namespace.this[0].metadata[0].name
    }
    spec = {
      podSelector = { matchLabels = { "app.kubernetes.io/name" = "scalardb-analytics-server" } }
      policyTypes = ["Ingress"]
      ingress = [
        {
          # K8s app namespace からの通信（アプリ Pod）
          from  = [{ namespaceSelector = { matchLabels = { "kubernetes.io/metadata.name" = "app" } } }]
          ports = [{ port = 11051, protocol = "TCP" }, { port = 11052, protocol = "TCP" }]
        },
        {
          # クラスタの外（EMR・Dataproc）からの通信。NodePort は SNAT によりノード IP で届くため VPC CIDR で許可。
          # 内部 LoadBalancer は externalTrafficPolicy: Local にすると送信元 IP のまま届き、同じ範囲に当たる。
          from  = [{ ipBlock = { cidr = var.vpc_cidr } }]
          ports = [{ port = 11051, protocol = "TCP" }, { port = 11052, protocol = "TCP" }]
        },
      ]
    }
  }

  depends_on = [kubernetes_namespace.this]
}

# analytics-cli（構築スクリプトが kubectl run で立てる使い捨て Pod）の通信。deny-all の下では
# どの許可にも当たらず、DNS も Server への通信も止まる（GKE の Dataplane V2 は強制する）。
# ラベルは scripts/setup-gcp-test/register-analytics-datasource.sh と scripts/setup-test.sh の
# --overrides が付ける値と同じ。ラベル・DNS・ポートは setup-gcp-test.spec.sh が照合する。
locals {
  analytics_cli_pod_labels = { "app.kubernetes.io/name" = "scalardb-analytics-cli" }
  # DNS。宛先を絞らない理由は allow-analytics-egress と同じ。
  analytics_cli_dns_ports = [{ port = 53, protocol = "UDP" }, { port = 53, protocol = "TCP" }]
  # ConfigMap analytics-cli-server-props が CLI に渡す 2 つ（catalog / metering）。
  analytics_cli_server_ports = [{ port = 11051, protocol = "TCP" }, { port = 11052, protocol = "TCP" }]
}

resource "kubernetes_manifest" "netpol_cli_egress" {
  count = var.enabled ? 1 : 0

  manifest = {
    apiVersion = "networking.k8s.io/v1"
    kind       = "NetworkPolicy"
    metadata = {
      name      = "allow-cli-egress"
      namespace = kubernetes_namespace.this[0].metadata[0].name
    }
    spec = {
      podSelector = { matchLabels = local.analytics_cli_pod_labels }
      policyTypes = ["Egress"]
      egress = [
        { ports = local.analytics_cli_dns_ports },
        {
          to    = [{ podSelector = { matchLabels = { "app.kubernetes.io/name" = "scalardb-analytics-server" } } }]
          ports = local.analytics_cli_server_ports
        },
      ]
    }
  }

  depends_on = [kubernetes_namespace.this]
}

resource "kubernetes_manifest" "netpol_allow_cli" {
  count = var.enabled ? 1 : 0

  manifest = {
    apiVersion = "networking.k8s.io/v1"
    kind       = "NetworkPolicy"
    metadata = {
      name      = "allow-cli-to-analytics"
      namespace = kubernetes_namespace.this[0].metadata[0].name
    }
    spec = {
      podSelector = { matchLabels = { "app.kubernetes.io/name" = "scalardb-analytics-server" } }
      policyTypes = ["Ingress"]
      ingress = [
        {
          # GKE では Pod の IP が vpc_cidr（ノードのサブネット）の外にあり、allow-app-to-analytics に当たらない
          # （AWS の VPC CNI は Pod に VPC の IP を振るので当たるが、Pod で選ぶ方が意図どおり）。
          from  = [{ podSelector = { matchLabels = local.analytics_cli_pod_labels } }]
          ports = local.analytics_cli_server_ports
        },
      ]
    }
  }

  depends_on = [kubernetes_namespace.this]
}

# ============================================================
# analytics-cli ConfigMap
# analytics-cli Job がサーバー接続先を参照するための設定
# ============================================================

resource "kubernetes_config_map" "analytics_cli_server_props" {
  count = var.enabled ? 1 : 0

  metadata {
    name      = "analytics-cli-server-props"
    namespace = kubernetes_namespace.this[0].metadata[0].name
  }

  data = {
    "server.properties" = <<-EOT
      scalar.db.analytics.client.server.host=${var.analytics_server_service_host}
      scalar.db.analytics.client.server.catalog.port=11051
      scalar.db.analytics.client.server.metering.port=11052
    EOT
  }

  depends_on = [kubernetes_namespace.this]
}
