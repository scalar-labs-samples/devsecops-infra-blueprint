cloud       = "gcp"
environment = "test"
project_id  = "my-infra-test"
region      = "asia-northeast1"

helm_charts = {
  # Kyverno は他の全ワークロードより先にインストールされる（main.tf の depends_on 参照）
  # chart バージョンは `helm search repo kyverno/kyverno` で最新を確認すること
  kyverno = {
    enabled = true
    # 3.9.1（アプリ v1.19.1）。NamespacedGeneratingPolicy を評価するのは 1.19 から。
    # 3.9.0 は生成物を消したら作り直す修正が未取り込みのため使わない。
    # 上げたら .gitlab-ci.yml の KYVERNO_CLI_VERSION（kyverno test の CLI）も同じアプリ版にし、KYVERNO_CLI_SHA256 も取り直す。
    # v1.20 は旧型 ClusterPolicy が消える版。ポリシー書き換えが済むまで上げない。
    version = "3.9.1"

    # test はアプリチームが最初に触る環境なので、アプリ側の作り込みで詰まる系を Audit にする。
    # 恒久対応が入ったら該当行を消すこと。一覧に無いキーは precondition で plan が失敗する。
    #
    # ValidatingPolicy（terraform/policies/）。キーはポリシー名のみ。
    # 既定は Audit（validationActions [Audit]）、"Enforce" と書くと [Deny] になる。
    # ただし旧型 ClusterPolicy を置き換えた 8 本（disallow-privileged-containers /
    # disallow-host-namespaces と checks/・httproute/ の 6 本）は既定が Enforce。緩めるならここで "Audit" と書く:
    #   pod-security-baseline/: disallow-capabilities / disallow-host-path / disallow-host-ports
    #     disallow-host-process / disallow-proc-mount / disallow-selinux / restrict-seccomp
    #     restrict-sysctls / disallow-privileged-containers / disallow-host-namespaces
    #   checks/: require-labels / restrict-service-type / restrict-image-allowlist
    #   httproute/: restrict-httproute-hostname / require-httproute-auth-plugin
    #     require-httproute-ip-restriction     ← base_domain 設定で生成
    # ClusterPolicy（キーは "<ポリシー名>" か "<ポリシー名>/<rule名>"）。verify-image-signature だけ。
    # ノードプール向けの 4 本（MutatingPolicy 3 本と require-resource-limits-pool-workloads）は、
    # namespace のラベル example.io/node-pool の検証用 namespace（main.tf の node_pool_check）だけが対象。
    # hostname を注入する MutatingPolicy（inject-httproute-hostname）も base_domain 設定で
    # 生成されるが、failureAction を持たないためこのマップの対象外。
    policy_failure_actions = {
      # AWS staging は Enforce。GCP test は Audit で入れ、違反を PolicyReport で棚卸ししてから上げる。
      "require-resource-limits-pool-workloads" = "Audit"

      restrict-image-allowlist = "Audit"
      require-labels           = "Audit"

      # HTTPRoute 系3本は AWS test と同じ Audit で始める。
      # 既定は Enforce だが、アプリ側 HTTPRoute に注釈が無い状態で Enforce にすると
      # デプロイが止まる。Audit の違反は PolicyReport に fail として記録され、
      # staging（Enforce）で落ちる変更を test の段階で予告する手段になる。
      # ⚠️ GCP test では予告も効かない。example.io/require-auth / example.io/require-ip-restriction
      # を持つ namespace が無く（keycloak は require_auth を渡していない）、
      # restrict-httproute-hostname も現状 keycloak の 1 本しか評価対象が無い。
      restrict-httproute-hostname      = "Audit"
      require-httproute-auth-plugin    = "Audit"
      require-httproute-ip-restriction = "Audit"
      # Deny にする。
      restrict-service-type = "Enforce"

      # Pod Security の ValidatingPolicy 10 本は Deny。
      disallow-capabilities          = "Enforce"
      disallow-host-namespaces       = "Enforce"
      disallow-host-path             = "Enforce"
      disallow-host-ports            = "Enforce"
      disallow-host-process          = "Enforce"
      disallow-privileged-containers = "Enforce"
      disallow-proc-mount            = "Enforce"
      disallow-selinux               = "Enforce"
      restrict-seccomp               = "Enforce"
      restrict-sysctls               = "Enforce"
    }
    allowed_images = [
      # Keycloak
      "quay.io/keycloak/keycloak:26.5.5",
      "adorsys/keycloak-config-cli:6.5.1-26.5.5@sha256:303b5c801fffbc34a8d47ff94bb7f00eba907418076a0061799424138ad16788",
      # External Secrets Operator
      "ghcr.io/external-secrets/external-secrets:v2.3.0",
      # Kong Gateway + Operator
      "kong/kong-gateway:3.14",
      "docker.io/kong/kong-operator:2.2.0",
      # Monitoring（Grafana Alloy / kube-state-metrics / node-exporter）
      "docker.io/grafana/alloy:v1.16.1",
      "registry.k8s.io/kube-state-metrics/kube-state-metrics:v2.18.0",
      "quay.io/prometheus/node-exporter:v1.11.1",
      "quay.io/prometheus-operator/prometheus-config-reloader:v0.81.0",
      # HashiCorp Vault 本体。タグは AWS test と同じ chart version 0.32.0 の appVersion。
      # chart 0.32.0 が実際に出すのはこの1本だけであることを
      # helm template で実測済み。agent injector（hashicorp/vault-k8s）と
      # CSI provider は、injector.enabled を charts/vault/values-gcpckms.yaml で、csi.enabled を
      # charts/vault/values.yaml で false にしているためレンダリングされず、ここには載せない。有効化するなら同時に足すこと。
      "hashicorp/vault:1.21.2",
      # ScalarDB Cluster / Schema Loader は AWS test と同じタグ（バージョンを揃える）。
      "ghcr.io/scalar-labs/scalardb-cluster-node-byol-premium:3.17.3",
      "ghcr.io/scalar-labs/scalardb-schema-loader:3.17.3",
      # ScalarDB Analytics Server。タグは下の helm_charts.scalardb_analytics.image_tag と同じ（main.tf の整合ガードが照合）。
      # AWS test の 3.17.1 とは揃えない。
      "ghcr.io/scalar-labs/scalardb-analytics-server-byol:3.19.0",
      # Analytics CLI（register-analytics-datasource が kubectl run で立てる Pod）。版は Server と同じで digest まで固定。
      # 文字列は scripts/setup-gcp-test/register-analytics-datasource.sh の ANALYTICS_CLI_IMAGE と同じ（spec が照合する）。
      "ghcr.io/scalar-labs/scalardb-analytics-cli:3.19.0@sha256:cc8ff072071cd6b2bf2c8f3fed7780e4ea466455c4bf1b29339fd43e7314de8e",
      # schema-loader-job.yaml の init container 用。
      "busybox:1.36.1",
      # Velero（バックアップ本体 + GCP プラグイン + snapshot-controller）。
      # 照合は Pod spec の image 文字列そのもの（Kyverno の {{ element.image }} は
      # request.object から取るのでレジストリ補完をしない）。本体は chart 既定が
      # docker.io 付き、プラグインは charts/velero/values-storage-gcs.yaml が
      # レジストリ無しで書くため、表記を揃えずそれぞれ実レンダリングに合わせる。
      "docker.io/velero/velero:v1.18.1",
      "velero/velero-plugin-for-gcp:v1.14.1",
      # piraeus snapshot-controller chart 4.0.0 の appVersion（helm show chart で実測）。
      # chart の版は modules/kubernetes/velero/main.tf の helm_release.snapshot_controller。
      "registry.k8s.io/sig-storage/snapshot-controller:v8.2.0",
      # kubecost chart 3.2.4 が出すイメージ。
      "icr.io/ibm-finops/agent:v1.0.25",
      "icr.io/kubecost/cost-model:3.2.4",
      "icr.io/kubecost/frontend:3.2.4",
      "docker.io/alpine/curl:8.17.0", # helm test フック
      # Kyverno（chart 3.9.1 / appVersion v1.19.1）。kyverno-cli と readiness-checker は helm フックの Job
      "reg.kyverno.io/kyverno/kyverno:v1.19.1",
      "reg.kyverno.io/kyverno/kyvernopre:v1.19.1",
      "reg.kyverno.io/kyverno/background-controller:v1.19.1",
      "reg.kyverno.io/kyverno/cleanup-controller:v1.19.1",
      "reg.kyverno.io/kyverno/reports-controller:v1.19.1",
      "reg.kyverno.io/kyverno/kyverno-cli:v1.19.1",
      "ghcr.io/kyverno/readiness-checker:v1.19.1",
    ]
    # この環境に入れる PolicyException（terraform/policies/exceptions/ のファイル名）。
    # 例外は namespace 名とラベルで決まるので、この環境で動いているものの例外だけを入れる。
    # 対象の namespace は除外リストから外した。
    policy_exceptions = [
      "gke-managed-namespaces",
      "kong-ingress-service",
      "node-exporter",
      "scalardb-analytics-internal-lb",
    ]
    # 例外が免除している範囲に、例外とは別に Audit だけで当てる（Pod は止めない）。
    # 免除された Pod が、例外を外したら何のポリシーで fail になるかを PolicyReport で見る。
    # 通知はまだ有効にしない（何が引っかかるかを見てから）。
    audit_exceptions = [
      "gke-managed-namespaces",
    ]
  }

  external_secrets = { enabled = true, version = "2.3.0" }

  # ⚠️ ttl を変えたら infra/terraform.tfvars の velero_backup_retention_days も合わせる
  # GCS 削除 = TTL + 2日バッファ（現在: TTL 7日 → 9日）。同値にするとバケット側が先に消す
  velero = {
    enabled  = true
    version  = "12.0.2"    # vmware-tanzu/velero chart（appVersion 1.18.1）
    schedule = "0 1 * * *" # 毎日 01:00 UTC
    ttl      = "168h0m0s"  # 7日
  }

  # 有効化前チェックリストは全項目消化済み。Vault の secret/test/scalardb 投入・
  # Cloud SQL の scalardb ロール作成は apply 済み。replicaCount: 1 × Spot VM
  # のため、ノード回収時は停止する（test は許容）。スキーマ投入は
  # `.gitlab-ci.yml` の `schema:load:gcp`（schema ステージ、manual）で行う。
  scalardb = { enabled = true, version = "1.10.4" }
  # 有効化済み。infra 層の scalardb_analytics_enabled も true が前提（こちらだけ true だと
  # main.tf の整合ガードが plan で止める）。Vault の値（put-vault-secrets の⑪）とロール
  # （create-db-roles の⑥〜⑨）は k8s 層の apply より先に要る。無効化は infra より先にこちらを false で apply。
  # image_tag は chart の appVersion に任せず明示する。infra 層の dataproc.analytics_spark_connector_version と
  # 上の Kyverno の許可タグに同じ値を書く（ずれると整合ガードが plan で止める）。
  scalardb_analytics = { enabled = true, version = "1.3.0", image_tag = "3.19.0" }
  kong_operator      = { enabled = true, version = "1.3.0" }

  monitoring = {
    enabled                    = true
    alloy_version              = "1.8.1"
    node_exporter_version      = "4.55.0"
    kube_state_metrics_version = "7.3.0"

    # ── 送信先設定（空文字 = 無効）──────────────────────────────
    # GitLab Observability。AWS test と同じ送信先に相乗りする。
    # GitLab プロジェクトを新設せず、Alloy が付与する CLUSTER_NAME でクラスタ名により
    # AWS test / GCP test を分離する。test は使い捨て前提なのでクォータと保持期間の共有は許容する。
    # OTLP HTTP: 14318 / OTLP gRPC: 14317
    gitlab_otlp_endpoint = "https://12345678.otel.gitlab-o11y.com:14318"

    # Grafana スタック（Loki/Tempo/Prometheus を使う場合は空文字を書き換える）
    loki_endpoint               = "" # 例: "http://loki.monitoring.svc.cluster.local:3100/loki/api/v1/push"
    tempo_endpoint              = "" # 例: "tempo.monitoring.svc.cluster.local:4317"
    prometheus_remote_write_url = "" # 例: "http://prometheus.monitoring.svc.cluster.local:9090/api/v1/write"

    # トレース設定（受けたトレースはサンプリング後 GitLab Observability に送る。送り手は Kong の opentelemetry
    # プラグイン。kubernetes/test/kong/overlays/gcp が components/plugins-otel を読み込む）
    traces_sampling_rate = 1.0  # 100%
    enable_kong_otel     = true # Kong OTel プラグイン連携。DataPlane は既に導入済み。
  }

  # チャート・イメージタグは AWS test（0.32.0 / hashicorp/vault:1.21.2）と揃えている。
  # values は values.yaml + values-gcpckms.yaml の2枚重ねで、gcpckms seal・standalone は values-gcpckms.yaml 側にある。
  # WI アノテーション・storageClass は values ではなく helm set で入る（modules/kubernetes/vault）。
  # この values 2枚で chart 0.32.0 が出すイメージは hashicorp/vault:1.21.2 の1本だけ
  # （helm template で実測）。上の kyverno.allowed_images と一致。
  # 版を上げるとき・injector や csi を有効化するときは再測して allowed_images を合わせること。
  vault = { enabled = true, version = "0.32.0" }

  # charts/keycloak にクラウド別 values は存在せず（AWS test でも values-aws.yaml は無い）、
  # モジュールにも AWS 固有ロジックは無いため AWS test と同じバージョンをそのまま指定する。
  # 有効化の前提: Vault の secret/test/keycloak と、Cloud SQL 上の keycloak ロール・同名データベース。
  # values-test.yaml の KC_DB_URL は .../keycloak を指すが、modules/gcp/database が
  # 作る DB は database_name（既定 infra）の 1 個だけで、この 2 つは put-vault-secrets.sh /
  # create-db-roles.sh が作る。どちらも無いまま apply すると ExternalSecret 解決失敗か
  # database "keycloak" does not exist で Pod が起動せず、keycloak-config-cli の Job も 15m
  # タイムアウトで落ちる。
  keycloak = { enabled = true, version = "7.1.9" }

  # kubecost/kubecost 3.x（2.x の cost-analyzer は Prometheus 必須で入らない）
  kubecost = { enabled = true, version = "3.2.4" }

  # VerticalPodAutoscaler の一覧（terraform/charts/vpa）。version は無い（ローカル chart）。
  # CRD は infra 層の enable_vertical_pod_autoscaling = true を apply すると入る。
  # infra 層の apply 前に true にすると modules/kubernetes/vpa の precondition が plan で止める。
  # 全対象 updateMode: Off（推奨値を出すだけ。Pod の requests は変えない）。
  vpa = { enabled = true }
}

# Kubernetes Gateway API（standard channel）CRD バージョン
gateway_api_crds_version = "1.6.0"

# keycloak-config-cli: digest固定必須（master-realm管理者権限でJobを動かすため、
# タグのみ固定だと Docker Hub 側でタグの中身が差し替えられた場合に無検証で実行してしまう）。
# modules/kubernetes/keycloak-config-cli の variable "image" の validation が plan で強制する。
# AWS test と同一イメージ・同一 digest（Container Scanning の対象イメージも共通、mirror は
# GitLab プロジェクト単位で cloud 非依存のため新設は不要）。
keycloak_config_cli_image = "adorsys/keycloak-config-cli:6.5.1-26.5.5@sha256:303b5c801fffbc34a8d47ff94bb7f00eba907418076a0061799424138ad16788"

# kubecost UI を開いてよい送信元 CIDR（ip-restriction）。infra の master_authorized_networks の office と同じ出口 IP。
# 社内 WiFi の IP が変わったら、infra / aws/test と合わせてここも直す。
kubecost_allowed_cidrs = ["203.0.113.10/32"]
