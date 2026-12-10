locals {
  # 呼び出し側が RBAC 等で同じ namespace を指すときは output "namespace" を参照する。
  namespace = "scalardb"
}

resource "kubernetes_namespace" "this" {
  count = var.enabled ? 1 : 0

  metadata {
    name = local.namespace
    # ノードプールのラベル。Kyverno が nodeSelector / toleration を注入する。
    labels = var.node_pool == null ? {} : { "example.io/node-pool" = var.node_pool }
  }
}

# db_type（rds/mysql/dynamo）と charts/scalardb/values-db-*.yaml の実ファイル名が
# 一致しないため（歴史的経緯でファイル名が postgresql/mysql/dynamodb 表記）対応表を持つ。
# このファイルは staging（ArgoCD）と test（本モジュールの helm_release）の両方から
# 参照される共有ファイルのため、クラウド識別子のみを付与し環境名は含めない。
locals {
  db_type_values_file = {
    rds              = "postgresql-aws"
    mysql            = "mysql-aws"
    dynamo           = "dynamodb-aws"
    postgresql-azure = "postgresql-azure"
    postgresql-gcp   = "postgresql-gcp"
  }

  # JDBC で DB サブネットへの egress（5432）と DB 認証情報（ExternalSecret）が必要な DB バックエンド。
  # CA 証明書バンドルの要否（needs_ca_bundle）とは別軸なので分離する。
  # dynamo のみ非 JDBC のため、新規 db_type 追加時はここを変更不要。
  is_jdbc_db = var.db_type != "dynamo"

  # CA 証明書バンドルの取得・ConfigMap 化が必要な DB バックエンド（AWS RDS/Aurora 系のみ）。
  needs_ca_bundle = contains(["rds", "mysql"], var.db_type)

  # rds-ca-cert ConfigMap を作り values-db-postgresql-aws.yaml がマウントする条件。
  # ConfigMap の作成条件と sslrootcert の指定条件が別々に書かれるとパスに実体が無くなるため
  # 単一ソースにする。db_type 廃止ではこの local を ca_bundle_url の有無に置き換える。
  mounts_pg_ca = var.db_type == "rds"

  # values-{environment}.yaml の contact_points に埋める JDBC の SSL パラメータ。
  # CA をマウントする経路だけ証明書検証まで行う。verify-ca はチェーンしか見ないため、
  # 同リージョンの任意の RDS 証明書が通る（CA バンドルは ap-northeast-1 の全アカウント共通）。
  # verify-full はホスト名も検証する。RDS のサーバ証明書は CN がエンドポイント DNS 名で、
  # app_db_address には aws_db_instance.address（同じ DNS 名）を渡している。
  # sslrootcert のパスは values-db-postgresql-aws.yaml の extraVolumeMounts.mountPath と対で維持する。
  # Terraform 経路では values-{environment}.yaml が後勝ちのため、db_type=mysql でも
  # values-test.yaml の postgresql 接続文字列にこの値が入る（＝mysql は test 未対応）。
  # ArgoCD（staging）は values-db-*.yaml が最後に来るため mysql 接続文字列が有効。
  db_ssl_params = local.mounts_pg_ca ? "ssl=true&sslmode=verify-full&sslfactory=org.postgresql.ssl.LibPQFactory&sslrootcert=/home/scalardb/.postgresql/root.crt" : "ssl=true&sslmode=require"
}

data "http" "rds_ca_bundle" {
  count = var.enabled && local.needs_ca_bundle ? 1 : 0

  url                = var.rds_ca_bundle_url
  request_timeout_ms = 10000

  retry {
    attempts = 2
  }

  lifecycle {
    precondition {
      condition     = var.rds_ca_bundle_url != null
      error_message = "db_type=${var.db_type} の場合 rds_ca_bundle_url を呼び出し元で組み立てて渡してください。"
    }
    postcondition {
      condition     = self.status_code == 200
      error_message = "RDS CA バンドルの取得に失敗しました（HTTP ${self.status_code}）。URL: ${self.url}"
    }
    # 200 で返る HTML エラーページ・切り詰められた PEM を掴む。verify-full 以降は
    # ConfigMap の中身が接続成立の前提になるため、内容を見ない検査は fail-open になる。
    postcondition {
      condition     = can(regex("-----BEGIN CERTIFICATE-----", self.response_body))
      error_message = "RDS CA バンドルが PEM ではありません（URL: ${self.url}）。"
    }
  }
}

# PostgreSQL 用: PEM をそのまま ConfigMap に入れる（psql ドライバは PEM 直読み可能）
resource "kubernetes_config_map" "rds_ca_cert" {
  count = var.enabled && local.mounts_pg_ca ? 1 : 0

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
# MySQL 用: PEM → JKS 変換（data "external" 経由）
# MySQL Connector/J は PEM を直接読めず JKS 形式の truststore が必要。
# - Python スクリプトで証明書を分割（csplit 不使用 → macOS/Linux 両対応）
# - keytool で JKS 作成（CI: openjdk21-jre-headless + python3 が必要）
# - Terraform state で管理するため db_type 変更・destroy 時に自動削除される
# ============================================================

data "external" "mysql_jks" {
  count = var.enabled && var.db_type == "mysql" ? 1 : 0

  program = ["python3", "${path.module}/scripts/convert-jks.py"]

  query = {
    pem       = data.http.rds_ca_bundle[0].response_body
    storepass = var.mysql_truststore_pass
    # NOTE: storepass は Terraform state に平文で記録される。
    # data "external" は environment ブロックを持たないため query 経由が唯一の手段。
    # GitLab の Terraform state へのアクセスは CI ロール・プロジェクトメンバーに限定されており、
    # truststore パスワードの性質（アプリ証明書検証用）からリスクは許容範囲と判断。
  }

  lifecycle {
    precondition {
      condition     = var.mysql_truststore_pass != ""
      error_message = "db_type=mysql の場合 mysql_truststore_pass を設定してください（Vault の secret/${var.environment}/scalardb に truststore_pass キーが必要）"
    }
  }
}

resource "kubernetes_secret" "mysql_truststore" {
  count = var.enabled && var.db_type == "mysql" ? 1 : 0

  metadata {
    name      = "rds-mysql-truststore"
    namespace = kubernetes_namespace.this[0].metadata[0].name
  }

  binary_data = {
    "truststore.jks" = data.external.mysql_jks[0].result.jks_b64
  }

  depends_on = [kubernetes_namespace.this, data.external.mysql_jks]
}

resource "helm_release" "this" {
  count = var.enabled && var.helm_deploy ? 1 : 0

  name       = "scalardb-cluster"
  repository = "https://scalar-labs.github.io/helm-charts"
  chart      = "scalardb-cluster"
  namespace  = kubernetes_namespace.this[0].metadata[0].name
  version    = var.chart_version

  atomic          = true
  cleanup_on_fail = true
  timeout         = 1200

  # values.yaml のコメント通り、scalardbClusterNodeProperties は values-{environment}.yaml に
  # 全プロパティを集約する設計のため、values-db-*.yaml は values-{environment}.yaml より先に
  # 読み込む（Helm は文字列値を丸ごと上書きするため、後勝ちで values-{environment}.yaml 側を
  # 最終的な値にする。逆順だと values-db-*.yaml 側の接続先決め打ち値で上書きされてしまう）。
  values = concat(
    [
      file("${path.module}/../../../charts/scalardb/values.yaml"),
      file("${path.module}/../../../charts/scalardb/values-db-${local.db_type_values_file[var.db_type]}.yaml"),
      templatefile("${path.module}/../../../charts/scalardb/values-${var.environment}.yaml", {
        APP_DB_ENDPOINT   = var.app_db_address
        APP_DB_PORT       = var.app_db_port
        APP_DB_SSL_PARAMS = local.db_ssl_params
      }),
    ],
    [for f in var.extra_values_files : file(f)],
    [yamlencode({ scalardbCluster = { podLabels = merge({ app = "scalardb-cluster" }, var.pod_labels) } })]
  )

  # mysql の場合: rds-mysql-truststore Secret が存在してから Helm を起動する（extraVolumes がマウントできないと Pod が Pending になる）
  depends_on = [kubernetes_namespace.this, kubernetes_config_map.rds_ca_cert, kubernetes_secret.mysql_truststore]
}

# ============================================================
# PodDisruptionBudget: scalardb-cluster
# 同時に追い出すのは 1 Pod まで。Ready でない Pod は常に追い出せる（replicaCount=1 の CrashLoop で drain を止めない）。
# unhealthyPodEvictionPolicy が kubernetes_pod_disruption_budget_v1 に無いため kubernetes_manifest で書く。
# ============================================================

resource "kubernetes_manifest" "pdb" {
  count = var.enabled ? 1 : 0

  manifest = {
    apiVersion = "policy/v1"
    kind       = "PodDisruptionBudget"
    metadata = {
      name      = "scalardb-cluster-pdb"
      namespace = kubernetes_namespace.this[0].metadata[0].name
    }
    spec = {
      maxUnavailable             = 1
      unhealthyPodEvictionPolicy = "AlwaysAllow"
      selector = {
        matchLabels = {
          "app.kubernetes.io/name" = "scalardb-cluster"
        }
      }
    }
  }

  depends_on = [kubernetes_namespace.this]
}

# ============================================================
# ServiceAccount: scalardb-cluster
# ============================================================
# chart は serviceAccountName 未設定だと別名(scalardb-cluster-sa)を自作するため、
# Terraform がこの名前で先行作成する（呼び出し元が values で明示した場合のみ Pod もこの SA を使う）。
# Workload Identity のアノテーションと scalardb-membership の RoleBinding がこの名前に依存する。
# ============================================================

resource "kubernetes_service_account" "scalardb_cluster" {
  # 手動削除されても Terraform が復旧できるよう、enabled であれば常に Terraform が管理する
  # （管理していなかった時期に実際に消えて復旧されなかった）。
  count = var.enabled ? 1 : 0

  metadata {
    name        = "scalardb-cluster"
    namespace   = kubernetes_namespace.this[0].metadata[0].name
    annotations = var.service_account_annotations
  }

  depends_on = [kubernetes_namespace.this]
}

resource "kubernetes_role" "scalardb_membership" {
  count = var.enabled ? 1 : 0

  metadata {
    name      = "scalardb-membership"
    namespace = kubernetes_namespace.this[0].metadata[0].name
  }

  rule {
    api_groups = [""]
    resources  = ["pods"]
    verbs      = ["get", "list"]
  }
}

resource "kubernetes_role_binding" "scalardb_membership" {
  count = var.enabled ? 1 : 0

  metadata {
    name      = "scalardb-membership"
    namespace = kubernetes_namespace.this[0].metadata[0].name
  }

  subject {
    kind      = "ServiceAccount"
    name      = "scalardb-cluster"
    namespace = kubernetes_namespace.this[0].metadata[0].name
  }

  role_ref {
    api_group = "rbac.authorization.k8s.io"
    kind      = "Role"
    name      = kubernetes_role.scalardb_membership[0].metadata[0].name
  }
}

# ============================================================
# ExternalSecret: scalardb-secret
# Vault パス secret/{env}/scalardb → K8s Secret scalardb-secret
# ============================================================

resource "kubernetes_manifest" "external_secret" {
  # DynamoDB は ScalarDB が IRSA 非対応のため、静的な Access Key を
  # scalardb-dynamo-iam モジュールが作成した IAM ユーザーから取得する。
  # RDS は DB 認証情報を取得する。
  count = var.enabled ? 1 : 0

  manifest = {
    apiVersion = "external-secrets.io/v1"
    kind       = "ExternalSecret"
    metadata = {
      name      = "scalardb-secret"
      namespace = kubernetes_namespace.this[0].metadata[0].name
    }
    spec = {
      refreshInterval = "1h"
      secretStoreRef = {
        kind = "ClusterSecretStore"
        name = var.secret_store_name
      }
      target = {
        name           = "scalardb-secret"
        creationPolicy = "Owner"
        deletionPolicy = "Retain"
      }
      data = concat(
        local.is_jdbc_db ? [
          { secretKey = "SCALAR_DB_USERNAME", remoteRef = { key = "${var.vault_secret_prefix}/scalardb", property = "db_username" } },
          { secretKey = "SCALAR_DB_PASSWORD", remoteRef = { key = "${var.vault_secret_prefix}/scalardb", property = "db_password" } },
        ] : [],
        var.db_type == "dynamo" ? [
          { secretKey = "SCALAR_DB_USERNAME", remoteRef = { key = "${var.vault_secret_prefix}/scalardb-dynamo", property = "access_key_id" } },
          { secretKey = "SCALAR_DB_PASSWORD", remoteRef = { key = "${var.vault_secret_prefix}/scalardb-dynamo", property = "secret_access_key" } },
        ] : [],
        var.db_type == "mysql" ? [
          { secretKey = "SCALAR_DB_TRUSTSTORE_PASS", remoteRef = { key = "${var.vault_secret_prefix}/scalardb", property = "truststore_pass" } },
        ] : [],
        [
          { secretKey = "SCALAR_DB_CLUSTER_LICENSE_KEY", remoteRef = { key = "${var.vault_secret_prefix}/scalardb", property = "license_key" } },
          { secretKey = "SCALAR_DB_CLUSTER_LICENSE_CHECK_CERT_PEM", remoteRef = { key = "${var.vault_secret_prefix}/scalardb", property = "license_check_cert_pem" } },
        ]
      )
    }
  }

  depends_on = [kubernetes_namespace.this]

  lifecycle {
    precondition {
      condition     = var.secret_store_ready
      error_message = "secret_store_ready が false です。ESO と vault モジュールの両方が有効になり ClusterSecretStore ${var.secret_store_name} が作成されるまでは ScalarDB Cluster が起動失敗します。"
    }
  }
}

# ============================================================
# ExternalSecret: scalardb-schema-secret（DynamoDB Schema Loader 専用）
# Vault パス secret/{env}/scalardb-dynamo-schema → K8s Secret scalardb-schema-secret
# scalardb-secret（実行用）とは別の、より強い権限（CreateTable等）を持つ
# IAM ユーザーの認証情報を Schema Loader Job にだけ渡す（権限分離）。
# ============================================================

resource "kubernetes_manifest" "external_secret_schema" {
  count = var.enabled && var.db_type == "dynamo" ? 1 : 0

  manifest = {
    apiVersion = "external-secrets.io/v1"
    kind       = "ExternalSecret"
    metadata = {
      name      = "scalardb-schema-secret"
      namespace = kubernetes_namespace.this[0].metadata[0].name
    }
    spec = {
      refreshInterval = "1h"
      secretStoreRef = {
        kind = "ClusterSecretStore"
        name = var.secret_store_name
      }
      target = {
        name           = "scalardb-schema-secret"
        creationPolicy = "Owner"
        deletionPolicy = "Retain"
      }
      data = [
        { secretKey = "SCALAR_DB_USERNAME", remoteRef = { key = "${var.vault_secret_prefix}/scalardb-dynamo-schema", property = "access_key_id" } },
        { secretKey = "SCALAR_DB_PASSWORD", remoteRef = { key = "${var.vault_secret_prefix}/scalardb-dynamo-schema", property = "secret_access_key" } },
      ]
    }
  }

  depends_on = [kubernetes_namespace.this]

  lifecycle {
    precondition {
      condition     = var.secret_store_ready
      error_message = "secret_store_ready が false です。ESO と vault モジュールの両方が有効になり ClusterSecretStore ${var.secret_store_name} が作成されるまでは Schema Loader が起動失敗します。"
    }
  }
}

# ============================================================
# NetworkPolicy: scalardb namespace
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

resource "kubernetes_manifest" "netpol_scalardb_egress" {
  count = var.enabled ? 1 : 0

  field_manager {
    force_conflicts = true
  }

  manifest = {
    apiVersion = "networking.k8s.io/v1"
    kind       = "NetworkPolicy"
    metadata = {
      name      = "allow-scalardb-egress"
      namespace = kubernetes_namespace.this[0].metadata[0].name
    }
    spec = {
      podSelector = { matchLabels = { "app.kubernetes.io/name" = "scalardb-cluster" } }
      policyTypes = ["Egress"]
      egress = concat(
        [
          {
            # DNS。宛先を絞らないのは、NodeLocal DNSCache があるクラスタでは同じノード上の
            # node-local-dns が応答し、podSelector も ipBlock も当たらないため。
            ports = [{ port = 53, protocol = "UDP" }, { port = 53, protocol = "TCP" }]
          },
        ],
        local.is_jdbc_db ? [
          {
            ports = [{ port = var.app_db_port, protocol = "TCP" }]
            to    = [for cidr in var.data_subnet_cidrs : { ipBlock = { cidr = cidr } }]
          },
        ] : [],
        var.db_type == "dynamo" ? [
          {
            # DynamoDB Gateway VPC Endpoint はルートテーブルで宛先を書き換えるだけで、
            # パケットの宛先自体は DynamoDB サービスのパブリック IP のまま（VPC CIDR外）。
            # そのため VPC CIDR ではなく、AWS 公式の DynamoDB IP レンジを明示的に許可する。
            ports = [{ port = 443, protocol = "TCP" }]
            to    = [for cidr in var.dynamodb_ip_ranges : { ipBlock = { cidr = cidr } }]
          },
          {
            # ScalarDB Cluster の Auth 機能が起動時に内部テーブルを createTableIfNotExists する際、
            # application-autoscaling も呼ぶため Interface Endpoint（VPC CIDR内）への経路が必要。
            ports = [{ port = 443, protocol = "TCP" }]
            to    = [{ ipBlock = { cidr = var.vpc_cidr } }]
          },
        ] : [],
        [
          {
            # Kubernetes API サーバー（kubernetes.default.svc の ClusterIP）へのアクセス用。
            # ClusterIP は VPC CIDR ではなく Service CIDR 側にあるため、上のルールでは
            # カバーされない。ScalarDB Cluster はメンバーシップ探索のために Kubernetes API
            # (Endpoints の読み取り) を呼び出すため必須。
            #
            # このルールが効くのは CNI が egress をサービス変換の前（pre-DNAT）で評価する
            # 場合だけ。GKE Dataplane V2 では効かないことを実測済みで、その場合は下の
            # api_server_cidrs 側が経路を作る（実測は variables.tf の api_server_cidrs の説明）。
            # AWS / Azure は未実測のため、このルールは残す。
            ports = [{ port = 443, protocol = "TCP" }]
            to    = [{ ipBlock = { cidr = var.service_cidr } }]
          },
        ],
        # サービス変換後（post-DNAT）の宛先で egress を評価する CNI 向け。GKE Dataplane V2 が
        # これに該当する。空リストならルールを生成しない ── ports だけ書いて to を空にすると
        # NetworkPolicy は「そのポートで全宛先許可」に退化するため、三項で丸ごと落とす
        # （dynamodb_ip_ranges を precondition で守っているのと同じ理由）。
        length(var.api_server_cidrs) > 0 ? [
          {
            ports = [{ port = 443, protocol = "TCP" }]
            to    = [for cidr in var.api_server_cidrs : { ipBlock = { cidr = cidr } }]
          },
        ] : [],
      )
    }
  }

  lifecycle {
    precondition {
      condition     = var.db_type != "dynamo" || length(var.dynamodb_ip_ranges) > 0
      error_message = "db_type=dynamo の場合 dynamodb_ip_ranges を空にできません（呼び出し元で data \"aws_ip_ranges\" \"dynamodb\" の cidr_blocks を渡してください）。空のまま生成すると NetworkPolicy が全宛先許可に退化します。"
    }
    precondition {
      condition     = !local.is_jdbc_db || length(var.data_subnet_cidrs) > 0
      error_message = "JDBC 系 db_type（dynamo 以外）では data_subnet_cidrs を空にできません。to = [] は NetworkPolicy の全宛先許可に退化します。"
    }
  }

  depends_on = [kubernetes_namespace.this]
}

resource "kubernetes_manifest" "netpol_schema_loader_egress" {
  count = var.enabled ? 1 : 0

  manifest = {
    apiVersion = "networking.k8s.io/v1"
    kind       = "NetworkPolicy"
    metadata = {
      name      = "allow-schema-loader-egress"
      namespace = kubernetes_namespace.this[0].metadata[0].name
    }
    spec = {
      podSelector = { matchLabels = { "batch.kubernetes.io/job-name" = "scalardb-schema-loader" } }
      policyTypes = ["Egress"]
      egress = concat(
        [
          {
            # DNS。宛先を絞らないのは、NodeLocal DNSCache があるクラスタでは同じノード上の
            # node-local-dns が応答し、podSelector も ipBlock も当たらないため。
            ports = [{ port = 53, protocol = "UDP" }, { port = 53, protocol = "TCP" }]
          },
        ],
        local.is_jdbc_db ? [
          {
            ports = [{ port = var.app_db_port, protocol = "TCP" }]
            to    = [for cidr in var.data_subnet_cidrs : { ipBlock = { cidr = cidr } }]
          },
        ] : [],
        var.db_type == "dynamo" ? [
          {
            # DynamoDB は Gateway Endpoint（宛先は DynamoDB のパブリック IP のまま）のため
            # 実 IP レンジを明示的に許可する。
            ports = [{ port = 443, protocol = "TCP" }]
            to    = [for cidr in var.dynamodb_ip_ranges : { ipBlock = { cidr = cidr } }]
          },
          {
            # application-autoscaling（CreateTable時のオートスケーリング設定）は Interface Endpoint
            # 経由でアクセスする。Interface Endpoint は private_dns_enabled=true のため宛先は
            # VPC CIDR 内に収まる（DynamoDB の Gateway Endpoint とは異なる挙動）。
            ports = [{ port = 443, protocol = "TCP" }]
            to    = [{ ipBlock = { cidr = var.vpc_cidr } }]
          },
        ] : [],
      )
    }
  }

  lifecycle {
    precondition {
      condition     = var.db_type != "dynamo" || length(var.dynamodb_ip_ranges) > 0
      error_message = "db_type=dynamo の場合 dynamodb_ip_ranges を空にできません（呼び出し元で data \"aws_ip_ranges\" \"dynamodb\" の cidr_blocks を渡してください）。空のまま生成すると NetworkPolicy が全宛先許可に退化します。"
    }
    precondition {
      condition     = !local.is_jdbc_db || length(var.data_subnet_cidrs) > 0
      error_message = "JDBC 系 db_type（dynamo 以外）では data_subnet_cidrs を空にできません。to = [] は NetworkPolicy の全宛先許可に退化します。"
    }
  }

  depends_on = [kubernetes_namespace.this]
}

resource "kubernetes_manifest" "netpol_allow_app" {
  count = var.enabled ? 1 : 0

  manifest = {
    apiVersion = "networking.k8s.io/v1"
    kind       = "NetworkPolicy"
    metadata = {
      name      = "allow-app-to-scalardb"
      namespace = kubernetes_namespace.this[0].metadata[0].name
    }
    spec = {
      podSelector = { matchLabels = { "app.kubernetes.io/name" = "scalardb-cluster" } }
      policyTypes = ["Ingress"]
      ingress = [
        {
          from  = [{ namespaceSelector = { matchLabels = { "kubernetes.io/metadata.name" = "app" } } }]
          ports = [{ port = 60053, protocol = "TCP" }]
        },
        {
          from  = [{ namespaceSelector = { matchLabels = { "kubernetes.io/metadata.name" = "monitoring" } } }]
          ports = [{ port = 9080, protocol = "TCP" }]
        },
        {
          # Scalar Manager の Pause Job 管理機能が Admin API（60053）を呼び出すために必要
          # NetworkPolicy は RPC メソッド単位では絞れないため、Admin API 全体（Pause Job 以外も含む）が
          # 到達可能になる点に注意（"app" namespace への既存の粒度と同じ）
          from = [{
            namespaceSelector = { matchLabels = { "kubernetes.io/metadata.name" = "scalar-manager" } }
            podSelector       = { matchLabels = { "app.kubernetes.io/name" = "scalar-manager" } }
          }]
          ports = [{ port = 60053, protocol = "TCP" }]
        },
      ]
    }
  }

  depends_on = [kubernetes_namespace.this]
}
