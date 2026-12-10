variable "enabled" {
  description = "ScalarDB Cluster のインストールを有効にするか"
  type        = bool
}

variable "chart_version" {
  description = "ScalarDB Cluster Helm chart のバージョン"
  type        = string
}

variable "app_db_address" {
  description = "app-db の RDS ホスト名（db_type=rds 時に必須）"
  type        = string
  default     = null
}

variable "app_db_port" {
  description = "app-db の RDS ポート番号（db_type=rds 時に必須）"
  type        = number
  default     = null
}


variable "data_subnet_cidrs" {
  description = "データサブネット CIDR のリスト（NetworkPolicy の RDS egress 制限に使用）"
  type        = list(string)
}

variable "vpc_cidr" {
  description = "VPC CIDR ブロック（NetworkPolicy の DynamoDB egress 制限に使用。DynamoDB VPC エンドポイント経由のトラフィックは VPC 内に収まるため）"
  type        = string
  default     = null
}

variable "dynamodb_ip_ranges" {
  description = "DynamoDB サービスの AWS 公式 IP レンジ（呼び出し元の data \"aws_ip_ranges\" から渡す）。NetworkPolicy の egress 許可に使用。db_type = dynamo のとき必須。"
  type        = list(string)
  default     = []
}

variable "service_cidr" {
  description = "クラスターの Service CIDR ブロック。NetworkPolicy の Kubernetes API サーバー egress 許可に使用する。kubernetes.default.svc の ClusterIP は VPC CIDR 外の Service CIDR 側にあるため、443 egress を VPC CIDR のみに絞ると API アクセスが失敗する。ただしこのルールが効くのは CNI が egress をサービス変換の前（pre-DNAT）で評価する場合だけで、GKE Dataplane V2 では効かない（api_server_cidrs の説明にある実測を参照）。"
  type        = string
  default     = null
}

variable "api_server_cidrs" {
  description = <<-EOT
    Kubernetes API サーバーの実体（サービス変換後の宛先）が載る CIDR。空のときはルールを生成しない。

    service_cidr のルールと排他ではなく、CNI が egress をサービス変換のどちら側で評価するかで
    必要なものが変わる。**GKE Dataplane V2 は post-DNAT の宛先で評価するため、service_cidr の
    ルールは効かない。** gcp/test で実測済み（2026-09-09。service_cidr のみ許可では
    kubernetes.default の ClusterIP に到達せず、master_ipv4_cidr_block のみ許可では到達する）。

    渡さないと ScalarDB Cluster のメンバーシップ探索（Endpoints の読み取り）が実行時に失敗する。
    plan では出ないので、GCP で enabled = true にする前に必ず渡すこと。

    単一 IP ではなく CIDR を渡す。コントロールプレーンの IP はアップグレードや修復で
    同レンジ内を移動する。

    AWS / Azure は未実測のため既定の空リストのままにし、service_cidr のルールに任せる。
  EOT

  type    = list(string)
  default = []

  # 空文字や不正な CIDR が 1 つでも混ざると、その ipBlock が NetworkPolicy に載った時点で
  # API サーバーへの経路が黙って壊れる（plan は通る）。dynamodb_ip_ranges と同じ趣旨で、
  # 「値が入っているのに効かない」状態を宣言の時点で落とす。
  validation {
    condition = alltrue([
      for cidr in var.api_server_cidrs : can(cidrhost(cidr, 0))
    ])
    error_message = "api_server_cidrs の要素はすべて CIDR 表記である必要があります（例: 172.16.0.0/28）。"
  }
}

variable "vault_secret_prefix" {
  description = "Vault シークレットパスのプレフィックス（例: test, staging）"
  type        = string
}

variable "rds_ca_bundle_url" {
  description = "RDS CA証明書バンドルの取得URL（呼び出し元で組み立てて渡す）。db_type が rds / mysql のとき必須。"
  type        = string
  default     = null
}

variable "extra_values_files" {
  description = "追加の Helm values ファイルパスのリスト。values.yaml → values-db-*.yaml → values-{environment}.yaml の後に重ねて適用される。nodeSelector はクラウドごとに異なるため charts/scalardb/values-{aws,gcp,azure}.yaml をちょうど 1 枚含めること。"
  type        = list(string)
  default     = []

  # nodeSelector は共有の values-{environment}.yaml ではなくクラウド別ファイルだけが持つ。
  # 渡し忘れると nodeSelector 無しでレンダリングされ、Pod が system ノードにも載る（plan では気づけない）。
  # 「空でない」だけだと values-scale-small.yaml のような別用途の 1 枚で通ってしまうため、
  # charts/scalardb/ 配下のクラウド別ファイルが「ちょうど 1 枚」含まれることを見る。
  # 2 枚以上を弾くのは、Helm のマップ合成で複数クラウドのラベルが同時に残り Pod が Pending に
  # なるため（本 MR が消した打ち消しファイルが必要になっていた状態そのもの）。
  # チャート名まで見るのは charts/scalardb-analytics/values-azure.yaml のような隣のチャートの
  # 同名ファイルを取り違えても素通りしないようにするため。
  validation {
    condition = !(var.enabled && var.helm_deploy) || length([
      for f in var.extra_values_files : f
      if can(regex("charts/scalardb/values-(aws|gcp|azure)\\.yaml$", f))
    ]) == 1
    error_message = "helm_deploy = true のときは extra_values_files に charts/scalardb/values-{aws,gcp,azure}.yaml をちょうど 1 枚含めてください。0 枚だと nodeSelector が付かず Pod が system ノードにも載り、2 枚以上だと複数クラウドのラベルが混在して Pod が Pending になります。"
  }
}

variable "helm_deploy" {
  description = "false にすると helm_release を作成しない（ArgoCD 管理に移行する場合に使用）。namespace / ConfigMap / NetworkPolicy 等の付随リソースは enabled=true であれば引き続き管理される。environment = \"staging\" では false 必須、\"test\" では true 必須（validation で plan を落とす）。"
  type        = bool
  default     = true

  # test は Terraform が helm_release を持つ（true）。staging は Argo CD の Application が持つ（false）。
  # staging で true を渡すと、同じ release を Terraform と Argo CD の両方が管理する（所有権の重複）。
  # 環境と helm_deploy の取り違えは plan では差分として見えにくいため、ここで plan を落とす。
  # environment は既定値を持たない。既定が test だと、渡し忘れた staging の root で
  # この validation が黙って通る。
  # environment 側の validation が先に落ちる値（test / staging 以外）はここでは見ない。
  validation {
    condition     = !(var.environment == "staging" && var.helm_deploy)
    error_message = "environment = \"staging\" では helm_deploy = false にしてください。staging の ScalarDB は Argo CD の Application が管理しており、true だと Terraform の helm_release と二重管理になります。"
  }

  validation {
    condition     = !(var.environment == "test" && !var.helm_deploy)
    error_message = "environment = \"test\" では helm_deploy = true にしてください。test に Argo CD の Application は無く、false だと ScalarDB の release をどこも持たなくなります。"
  }
}

variable "db_type" {
  description = "ScalarDB が使用する DB バックエンド種別（rds / mysql / dynamo / postgresql-azure / postgresql-gcp）。新規追加時は charts/scalardb/values-db-<値>.yaml と local.db_type_values_file を同時に更新すること。非 JDBC（dynamo 以外のフルマネージド KV）を追加する場合は local.is_jdbc_db の前提も見直すこと。"
  type        = string
  default     = "rds"

  validation {
    condition     = contains(["rds", "mysql", "dynamo", "postgresql-azure", "postgresql-gcp"], var.db_type)
    error_message = "db_type は 'rds'、'mysql'、'dynamo'、'postgresql-azure'、'postgresql-gcp' のいずれかを指定してください。"
  }
}

variable "mysql_truststore_pass" {
  description = "MySQL JKS truststore のパスワード。db_type=mysql のとき必須。Vault の secret/{env}/scalardb.truststore_pass から渡すこと。"
  type        = string
  sensitive   = true
  default     = ""
  # Vault に truststore_pass キーが無いと data source は null を返す（空文字列ではない）。
  # precondition の `!= ""` は null に対して true になり素通りしてしまうため、
  # nullable = false で null 自体を早期に弾き、分かりやすいエラーで止める。
  nullable = false
}

variable "environment" {
  description = "環境名（test / staging）。values-{environment}.yaml を選択するために使用する。"
  type        = string

  validation {
    condition     = contains(["test", "staging"], var.environment)
    error_message = "environment は 'test' または 'staging' のみ指定できます。"
  }
}

variable "secret_store_name" {
  description = "ExternalSecret が参照する ClusterSecretStore の名前。呼び出し元から module.kubernetes_vault.secret_store_name を渡すこと。"
  type        = string
  default     = "vault-backend"

  validation {
    condition     = can(regex("^[a-z0-9]([-a-z0-9]*[a-z0-9])?$", var.secret_store_name))
    error_message = "secret_store_name は RFC1123 準拠の名前（小文字英数字とハイフン）である必要があります。"
  }
}

variable "secret_store_ready" {
  description = "secret_store_name が指す ClusterSecretStore が実際に解決可能か。ESO と vault モジュールの両方が有効な場合のみ true にすること。false のまま設定すると ExternalSecret が secret_store_name を解決できず ScalarDB Cluster が起動失敗する。"
  type        = bool
}

variable "service_account_annotations" {
  description = "scalardb-cluster ServiceAccount に付与するアノテーション。クラウドプロバイダーの Workload Identity 設定に使用（例: GCP GKE Workload Identity は iam.gke.io/gcp-service-account、AWS IRSA は eks.amazonaws.com/role-arn）。cert-manager モジュールと同じ汎用 map(string) だが、こちらは Helm chart 経由ではなく kubernetes_service_account リソースに直接渡す。"
  type        = map(string)
  default     = {}
}

variable "pod_labels" {
  description = "Pod に付けるラベル（Kyverno require-labels の team / env）。app はモジュールが付ける。"
  type        = map(string)
  default     = {}
}

variable "node_pool" {
  description = "この namespace を乗せるノードプール（app または scalar）。指定すると namespace にラベル example.io/node-pool が付き、Kyverno（modules/kubernetes/kyverno）が nodeSelector / toleration の注入・resource limits の検査・Job / CronJob の退避の抑止を行う。null（既定）なら付けず、何も効かない。ラベルのキーと値は Kyverno 側のポリシーと同じ。"
  type        = string
  default     = null

  validation {
    condition     = var.node_pool == null || contains(["app", "scalar"], coalesce(var.node_pool, "-"))
    error_message = "node_pool は app か scalar にするか、指定しない（null）こと。"
  }
}
