# kubernetes レイヤーが infra レイヤーから受け取る正規化済みプラットフォーム情報。
# 3クラウドで同じキーを返す契約。
#
# キーの欠落・型の不一致は、この module を呼んだ環境 root の plan で落ちる。
# `config = map(string)` の素通し部分（object_storage / unseal / secret_store）は
# 型検証を持たないが、`templatefile` がテンプレート側の参照キー欠落を plan で検出する。
#
# コンポーネント別 map（annotations / pod_labels / buckets）のキーの有無の規約:
#   - 値が map のキー（annotations / pod_labels）は、そのコンポーネントを載せるクラウドが
#     キーを必ず置き、識別子が不要なときだけ空 map を入れる。消費側は `length(...) > 0` で
#     「意図的に無効」を判定し、キーごとの欠落は `Invalid index` で plan を落とす。
#     `try()` で包むと両者が同じ既定値に倒れて契約違反が無言で通るため使わない。
#     ただし pod_labels の消費者は Azure Workload Identity だけで、AWS / GCP は map 自体を
#     空（キー無し）にする。AWS / GCP の消費側はこのキーを index しない。
#   - 値が object のキー（buckets）は、実体が無いコンポーネントをキーごと落とす。
#     `name = ""` は「名前 "" のバケット」として plan / apply を通り実行時にしか
#     失敗しないため、空値を置く形は取らない。
#
# 必須キーを新しく足すとき:
#   この module（platform 契約）を呼ぶ root は GCP test / AWS test / AWS staging の3つ（Azure は追加予定）。
#   k8s レイヤーは `data.terraform_remote_state.infra.outputs.platform` をそのまま渡すため、
#   必須キーを足した瞬間、**3 root すべて**で該当 root の infra apply が終わるまで k8s レイヤーの
#   plan / apply が `attribute "<key>" is required` で落ちる。1クラウドだけの変更に見えても
#   影響は他クラウドの稼働環境に及ぶ。同一 MR に k8s レイヤーの消費コードまで
#   入れると、その赤い plan のまま merge 判断することになるため、消費コードは
#   「infra apply 後の別 MR」に分けること。

variable "platform" {
  description = "非機密のプラットフォーム情報。3クラウドで同じキーを返す。"

  type = object({
    cloud_provider = string # "aws" | "azure" | "gcp"。宣言（tfvars の cloud）との照合に使う
    environment    = string # "test" | "staging" | "production"。tf_state_address の取り違え検出に使う

    kubernetes = object({
      name = string
    })

    network = object({
      database_egress_cidrs = list(string) # NetworkPolicy egress（DB 用）
      # ノードとクラウド内部エンドポイントが所属するレンジ。
      # AWS: VPC CIDR / Azure: VNet CIDR / GCP: private サブネット CIDR。
      # 消費者は (a) NodePort ingress の送信元許可（SNAT でノード IP になる）と
      # (b) VPC 内エンドポイント宛 egress の許可。
      # Pod IP が含まれる保証は無い（AWS VPC CNI は含み、GKE の secondary range は含まない）。
      # 「クラスター内ワークロード全般」を指す用途には使わないこと。
      cluster_cidr = string
      service_cidr = string # Kubernetes Service CIDR（API サーバー egress 許可用）

      # Kubernetes API サーバーの post-DNAT 宛先 CIDR。GKE Dataplane V2 は service_cidr を
      # 見ないため必要。AWS は `service_cidr` ルールのみで稼働実績があるため空リストを返す
      # （VPC CNI は pre-DNAT 評価。Azure は 着手時に実測して埋める）。全クラウド必須キー。
      api_server_cidrs = list(string)
    })

    dns = object({
      base_domain = string # Kong 公開 URL のベースドメイン。空文字は「未設定」を表す
    })

    databases = map(object({ # 論理 DB 名 => 接続情報。"app-db" / "analytics-catalog-db" など
      engine        = string # "postgresql" | "mysql" | "dynamodb"
      port          = number
      ca_bundle_url = optional(string) # 証明書検証が必要なクラウドのみ URL。不要なら null
    }))

    object_storage = object({
      backend = string # "s3" | "azure" | "gcs"
      # コンポーネント名 => loki / tempo / velero / analytics_metering。
      # 実体の無いコンポーネントはキーごと落とす（ヘッダの規約）。
      buckets = map(object({
        name   = string      # バケット名 / コンテナ名。空文字は置かない
        config = map(string) # そのバックエンドが要求するキーのみ（素通し）
        #   s3    : { region }
        #   azure : { storage_account_name }
        #   gcs   : { project }
        # このキー名は消費側モジュール（modules/kubernetes/{loki,tempo,velero}）で
        # upper() され values テンプレートの変数名になる。改名する際は
        # terraform/charts/*/values-storage-*.yaml のテンプレート変数と同時に行うこと。
      }))
    })

    unseal = object({
      seal_type = string      # "awskms" | "azurekeyvault" | "gcpckms"
      config    = map(string) # その seal_type が要求するキーのみ（素通し）
    })

    workload_identity = object({
      mode = string # "irsa" | "azure-workload-identity" | "gke-workload-identity"
      # コンポーネント名 => ServiceAccount annotations / Pod ラベル。
      # 載せるコンポーネントはキーを必ず置き、識別子が不要なときだけ空 map（ヘッダの規約）。
      annotations = map(map(string))
      pod_labels  = map(map(string)) # Azure だけがコンポーネント別のキーを置く。AWS / GCP は {}（キー無し）
    })

    secret_store = object({
      provider_config = any         # ESO ClusterSecretStore の spec.provider にそのまま埋め込む（素通し）
      secret_names    = map(string) # 論理名 => クラウド側のシークレット名。無効な環境では null を許容する
    })

    storage_class = string # "gp3" | "managed-csi" | "standard-rwo"
  })

  validation {
    condition     = var.platform.storage_class != ""
    error_message = "platform.storage_class は空文字を指定できません。infra 層の outputs.tf を確認してください。"
  }
}

variable "platform_secrets" {
  description = "機密のプラットフォーム情報。キーは3クラウドで同じ。"
  sensitive   = true

  type = object({
    kubernetes_host    = string
    kubernetes_ca      = string
    kubernetes_auth    = map(string) # provider の認証材料。クラウドが要求するキーのみ（素通し）
    database_endpoints = map(string) # platform.databases と同じキー
  })
}
