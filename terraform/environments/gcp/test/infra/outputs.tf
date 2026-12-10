# ============================================================
# kubernetes root (terraform/environments/gcp/test/kubernetes/) が
# terraform_remote_state でこの state を参照するために公開する outputs。
#
# platform / platform_secrets は platform 契約が定める、
# 3クラウド共通のキーで正規化した object。kubernetes root は
# modules/contracts/platform 経由でこの2つを受け取り、キーの欠落・型の不一致を
# plan で検出する。
#
# それ以外の output は GCP にしか存在しない・契約に居場所が無いもの（named output
# として残す）。
# ============================================================

locals {
  # engine / port は module.database の output（実リソースの database_version から導出）を読む。
  # ここにリテラルで書くとモジュール側の database_version validation を緩めた瞬間に
  # ポートだけ取り残され、plan も validate も通ったまま実行時に接続失敗する。
  platform_databases = {
    for k, engine in module.database.instance_engines : k => {
      engine        = engine
      port          = module.database.instance_ports[k]
      ca_bundle_url = null # PSC 経由のため CA バンドルは配れない（検証要否は未決定）
    }
  }

  # コンポーネント名 => Workload Identity GSA のメールアドレス。
  # workload_identities のキーがそのままコンポーネント名になる。
  # 契約のキー規約（modules/contracts/platform/variables.tf のヘッダ）どおり、この環境に
  # 載せるが GSA を要らないコンポーネントは空 map のキーを置く。載せていないコンポーネントは
  # キーごと無く、消費側の直接インデックスが plan で Invalid index になる。
  platform_workload_identity_annotations = merge(
    # workload_identities から external_secrets が消えたときに、消費側を Invalid index で
    # 止めず「無効」に倒すためのフォールバック。
    # scalardb_analytics は kubernetes 層が enabled = false でも直接引く。workload_identities から
    # 外したときに Invalid index で落とさないためのフォールバック。
    # 空 map のまま有効化されると WI 無しで起動する。infra 側は scalardb-analytics.tf の
    # precondition が、kubernetes 側は整合ガードが iam.gke.io/gcp-service-account キーの有無を見て止める。
    { external_secrets = {}, scalardb_analytics = {} },
    {
      for component, email in module.kubernetes_cluster.workload_identity_emails :
      component => { "iam.gke.io/gcp-service-account" = email }
    }
  )

  gcs_bucket_names = {
    velero             = module.storage.velero_bucket_name
    analytics_metering = module.storage.analytics_metering_bucket_name
  }

  # 無効化されたバケット（module.storage が空文字を返す）はキーごと落とす。空文字を渡すと
  # 名前 "" のバケットに向けて Velero が install され、実行時にしか失敗しない。キーが無ければ
  # 消費側が plan の時点で Invalid index で止まる。
  platform_object_storage_buckets = {
    for component, name in local.gcs_bucket_names : component => {
      name   = name
      config = { project = var.project_id }
    }
    if name != ""
  }
}

# ============================================================
# platform 契約（platform / platform_secrets）
# ============================================================

output "platform" {
  description = "kubernetes レイヤーに渡す正規化済みプラットフォーム情報（非機密）。3クラウドで同じキーを返す。"

  value = {
    cloud_provider = "gcp"
    environment    = local.environment

    kubernetes = {
      name = module.kubernetes_cluster.cluster_name
    }

    network = {
      # PSC コンシューマの内部アドレスは data サブネットのレンジから払い出される
      # （module.network.psc_consumer_addresses）。PSA 時代は専用の psa_cidr レンジを
      # egress destination にしていたが、PSC 化により data_subnet_cidr がその役割を持つ。
      database_egress_cidrs = [module.network.data_subnet_cidr]

      # GCP はカスタムモード VPC のため単一の VPC CIDR を持たない。GKE ノードと
      # Dataproc ワーカー（EMR 相当）は同じ private サブネットに置かれるため、
      # AWS の VPC CIDR / Azure の VNet CIDR に相当するのは private サブネット CIDR
      # （modules/kubernetes/scalardb-analytics の NodePort 経由 ingress 許可レンジに使用）。
      # GKE の Pod IP は secondary range (gke_pods_cidr) から払い出されるためこの値に
      # 含まれない。Pod IP が要る消費者はこのキーを使わないこと（契約側の説明を参照）。
      cluster_cidr = module.network.private_subnet_cidr
      service_cidr = module.kubernetes_cluster.service_cidr

      # GKE Dataplane V2 は service_cidr を見ないため control plane の CIDR を渡す。
      api_server_cidrs = module.kubernetes_cluster.api_server_cidrs
    }

    # ゾーンは dns.tf、ワイルドカード A レコードは kubernetes 層（Kong の LB アドレスに依存）。
    dns = {
      base_domain = var.base_domain
    }

    databases = local.platform_databases

    object_storage = {
      backend = "gcs"
      buckets = local.platform_object_storage_buckets
    }

    unseal = {
      seal_type = "gcpckms"
      config = {
        project    = var.project_id
        region     = var.region
        key_ring   = module.kms.key_ring_name
        crypto_key = module.kms.vault_unseal_crypto_key_name
      }
    }

    workload_identity = {
      mode        = "gke-workload-identity"
      annotations = local.platform_workload_identity_annotations
      pod_labels  = {} # Azure 以外は空
    }

    # クラウド固有の記述をこの層に閉じ込めるため、provider ブロックの中身は infra 層で組む。
    # kubernetes 層は中身を解釈せず ClusterSecretStore にそのまま埋め込む。
    #
    # ⚠️ 実クラスターで未検証。形は ESO 公式の gcpsm provider に合わせている:
    # https://external-secrets.io/latest/provider/google-secrets-manager/
    # ClusterSecretStore はまだこの環境に無い（参照実装は aws/test の module "cloud_secret_store"）。
    # 作る回のゲート条件は annotation の有無ではなく secret 単位の binding の有無
    # （secret_names が非空）で見ること。GCP の GSA には Secret Manager のロールが 0 個で
    # annotation だけ常に非空なので、AWS の length(annotations["external_secrets"]) > 0 を
    # 写すと store が SecretSynced=False のまま居座る（ESO は失敗時も旧 Secret を消さない）。
    secret_store = {
      provider_config = {
        gcpsm = {
          projectID = var.project_id
          auth = {
            workloadIdentity = {
              clusterProjectID = var.project_id
              clusterLocation  = var.region
              clusterName      = module.kubernetes_cluster.cluster_name
              serviceAccountRef = {
                name      = "external-secrets"
                namespace = "external-secrets"
              }
            }
          }
        }
      }
      # Secret Manager 経由で配る論理シークレットが GCP にはまだ 1 つも無いため空 map。
      # AWS の scalardb_analytics_metering に相当するものは、GCP では Workload Identity で
      # 書くため配るシークレットは無い。
      secret_names = {}
    }

    storage_class = "standard-rwo"
  }
}

output "platform_secrets" {
  description = "kubernetes レイヤーに渡す機密情報。キーは3クラウドで同じ。"
  sensitive   = true

  # PSC コンシューマの内部アドレスが未割当のインスタンスは空文字を返す。map(string) は
  # 空文字を通すため platform 契約の型検査では止まらず、helm values に空のアドレスが入って
  # 実行時に接続失敗する。
  #
  # この root の配線（psc_consumer_endpoints のキーを var.database.instances から作り、値に
  # module.database.psc_service_attachment_link を引く）では一部欠けは作れない（渡し忘れ自体は
  # module.network 側の default 撤廃により Missing required argument で plan が落ち、この
  # precondition には届かない）。ここでの意味は「呼び出し元が将来別の map を渡した場合の保険」
  # であり、対称差（キー集合が完全一致すること）を見る。
  precondition {
    condition = length(setsubtract(keys(var.database.instances), keys(module.network.psc_consumer_addresses))) == 0 && length(setsubtract(keys(module.network.psc_consumer_addresses), keys(var.database.instances))) == 0 && alltrue([
      for ip in module.network.psc_consumer_addresses : ip != null && ip != ""
    ])
    error_message = "platform_secrets.database_endpoints のキーが database.instances と一致しない、または空のアドレスを含みます。module.network の全インスタンスに PSC コンシューマの内部アドレスが割り当たっているか確認してください。"
  }

  value = {
    kubernetes_host = module.kubernetes_cluster.cluster_endpoint
    kubernetes_ca   = module.kubernetes_cluster.cluster_ca_certificate
    # root の google_client_config から取得するため、platform.kubernetes.name 以外に
    # 追加の認証材料は不要。
    kubernetes_auth    = {}
    database_endpoints = module.network.psc_consumer_addresses
  }
}

# ============================================================
# GCP にしか存在しない・契約に居場所が無いもの（named output として残す）
# ============================================================

output "network_id" {
  description = "VPC Network ID"
  value       = module.network.network_id
}

output "network_self_link" {
  description = "VPC Network self link"
  value       = module.network.network_self_link
}

output "private_subnet_id" {
  description = "private サブネット ID（GKE ノードプール配置先）"
  value       = module.network.private_subnet_id
}

output "private_subnet_self_link" {
  description = "private サブネット self link"
  value       = module.network.private_subnet_self_link
}

output "data_subnet_id" {
  description = "data サブネット ID。Cloud SQL の PSC コンシューマエンドポイントを配置する。"
  value       = module.network.data_subnet_id
}

output "gke_pods_range_name" {
  description = "GKE Pod 用 Secondary IP Range 名"
  value       = module.network.gke_pods_range_name
}

output "gke_services_range_name" {
  description = "GKE Service 用 Secondary IP Range 名"
  value       = module.network.gke_services_range_name
}

output "nat_external_ip" {
  description = "Cloud NAT の出口 IP（MANUAL_ONLY の静的 IP）。GKE コントロールプレーンの許可リストに自動追加される値（apply 後に `gcloud compute routers get-nat-ip-info` の出力と一致することを確認する）。"
  value       = module.network.nat_external_ip
}

output "analytics_metering_bucket_url" {
  description = "Analytics Metering GCS バケット URL（gs://...）。契約①の object_storage.buckets はバケット名のみを持つため、URL 形式が要る消費者向けに named output として残す。"
  value       = module.storage.analytics_metering_bucket_url
}

output "velero_bucket_url" {
  description = "Velero バックアップ GCS バケット URL（gs://...）。enable_velero_bucket = false の場合は空文字列。契約①の object_storage.buckets はバケット名のみを持つため、URL 形式が要る消費者向けに named output として残す。"
  value       = module.storage.velero_bucket_url
}

output "kms_key_ring_id" {
  description = "KMS KeyRing ID"
  value       = module.kms.key_ring_id
}

output "kubernetes_version" {
  description = "GKE コントロールプレーンの Kubernetes バージョン（ノードプールの版は含まない。マイナー版を上げた直後は、ノードプールがこれより古いことがある）"
  value       = module.kubernetes_cluster.kubernetes_version
}

output "node_group_names" {
  description = "App Node Pool 名のマップ（キー: node_groups のキー）"
  value       = module.kubernetes_cluster.node_group_names
}

output "gitlab_runner_instance_name" {
  description = "GitLab Runner VM 名"
  value       = module.gitlab_runner.instance_name
}

output "gitlab_runner_service_account_email" {
  description = "GitLab Runner SA のメールアドレス（WIF 経由の Terraform 操作権限付与時に使用）"
  value       = module.gitlab_runner.service_account_email
}

output "gitlab_runner_token_secret_id" {
  description = "Runner トークンを保管した Secret Manager シークレット ID"
  value       = module.gitlab_runner.runner_token_secret_id
}

# module.gcp_vault_auth（module.vault の cloud_auth.gcp から分割）の bound_service_accounts に渡す3本
# （bastion_service_account_email / ci_plan_refresh_sa_email / ci_apply_sa_email）。
# kubernetes root に命名規則を写さないよう、導出はこの層に一本化する。
# 件数ではなく名指しで書く。件数だけ書くと本数が変わったとき黙って嘘になる。
output "bastion_service_account_email" {
  description = "踏み台専用 SA のメールアドレス。kubernetes レイヤーの module.gcp_vault_auth が bound_service_accounts に使う。"
  value       = module.network.bastion_service_account_email
}

output "ci_plan_refresh_sa_email" {
  description = "global/gcp の命名規則から導出した plan(refresh) SA（main ブランチのみ impersonate 可能）のメールアドレス。ci_plan の代わりにこちらを kubernetes レイヤーの module.gcp_vault_auth が bound_service_accounts に使う。"
  value       = local.ci_plan_refresh_sa_email
}

output "ci_apply_sa_email" {
  description = "global/gcp の命名規則から導出した apply SA のメールアドレス。kubernetes レイヤーの module.gcp_vault_auth が bound_service_accounts に使う。"
  value       = local.ci_apply_sa_email
}

# Vault の bound_service_accounts からは外れたが、output 自体は残す（上の3本には含まれない）。
# assert_ci_sa_identity_matches（scripts/setup-gcp-test/lib/common.sh）が local を
# 参照しているため、ここで output から外すと tflint の terraform_unused_declarations に
# 引っかかる。ci_plan SA 自体も .gcp_terraform_base の既定 SA として使われ続けている。
output "ci_plan_sa_email" {
  description = "global/gcp の命名規則から導出した plan SA（全ブランチ可）のメールアドレス。Vault の bound_service_accounts には使わない。assert_ci_sa_identity_matches の照合対象として output を維持している。"
  value       = local.ci_plan_sa_email
}

# Cloud DNS ゾーン。レコードは Kong の LB アドレスに依存するため kubernetes 層が作る。
# AWS の kong_zone_id と同じ役割で、platform 契約には入れない。
output "kong_zone_name" {
  description = "Kong 公開ドメインの Cloud DNS ゾーン名。kubernetes 層がワイルドカード A / CAA レコードを作るのに使う（google_dns_record_set の managed_zone に渡す値）。AWS の kong_zone_id と役割は同じだが名前は揃えていない: Cloud DNS はゾーン名そのものが API の識別子で、Route53 の hosted zone ID に当たる値が存在しないため、kong_zone_id という名前にすると中身と食い違う。"
  value       = google_dns_managed_zone.kong.name
}

# kubernetes 層の vpa chart の前提（CRD）。AWS は CRD を kubernetes 層の上流 chart が入れるので platform 契約には入れない。
output "vertical_pod_autoscaling_enabled" {
  description = "GKE 組み込みの VPA が有効か。kubernetes 層が helm_charts.vpa.enabled = true を許すかの判定に使う（modules/kubernetes/vpa の crd_installed）。"
  value       = module.kubernetes_cluster.vertical_pod_autoscaling_enabled
}

output "kong_zone_nameservers" {
  description = "Kong 公開ドメインのゾーンのネームサーバー。親ゾーン（AWS Route53 の example.com）への NS 委任に使う（scripts/setup-gcp-test.sh の delegate-dns が terraform output で読む。kubernetes root は消費しない）。"
  value       = google_dns_managed_zone.kong.name_servers
}

output "database_instance_connection_names" {
  description = "Cloud SQL 接続名のマップ（PROJECT:REGION:INSTANCE 形式）。Cloud SQL Auth Proxy 使用時に指定する。"
  value       = module.database.instance_connection_names
}

# kubernetes 層（kubernetes/main.tf）の整合ガードが、helm_charts.scalardb_analytics.enabled との整合を確認するために読む。
# infra が false のまま kubernetes 側だけ true にすると、Service に渡す IP が無いまま有効化される。
# platform 契約（platform）には入れない: 必須キーを足すと AWS test / staging を含む kubernetes 層の plan が
# GCP の infra apply まで落ち、GCP にしか無い値でもある。
output "scalardb_analytics_enabled" {
  description = "infra 層が ScalarDB Analytics Server 用の内部 IP を予約したかどうか。"
  value       = var.scalardb_analytics_enabled
}

# object で包む: 値が null の root output は state に保存されず、remote state からの参照が
# Unsupported attribute で落ちる。object の属性の null は state に残る（Terraform 1.14.8 で実測）。
output "scalardb_analytics_server" {
  description = "ScalarDB Analytics Server の内部 LoadBalancer 用に予約した IP（ip）と、Dataproc に入れる Spark コネクタの版（spark_connector_version）。ip は kubernetes 層のモジュールが作る内部 LoadBalancer Service に固定 IP として渡す。scalardb_analytics_enabled = false のとき ip は null。spark_connector_version は kubernetes 層の整合ガードが Server の image タグと照合する。"
  value = {
    ip                      = var.scalardb_analytics_enabled ? google_compute_address.scalardb_analytics_server[0].address : null
    spark_connector_version = var.dataproc.analytics_spark_connector_version
  }
}

# Kong のアクセスログのログ名（kong-access-logs.tf）。Sink の filter と _Default からの除外が同じ名前を見るので、
# kubernetes 層の Alloy は同じ文字列を書き直さずにここから読んで gcp.log_name に入れる（食い違うと 30 日で消える）。
# platform 契約（platform）には入れない: GCP にしか無い値で、必須キーを足すと他クラウドの kubernetes 層の plan まで落ちる。
output "kong_access_log_id" {
  description = "Kong のアクセスログを 90 日のバケットへ振り分けるログ名（Cloud Logging の log_id）。Alloy が gcp.log_name に入れる。"
  value       = local.kong_access_log_id
}
