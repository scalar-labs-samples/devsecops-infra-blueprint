variable "enabled" {
  description = "Vault のインストールを有効にするか"
  type        = bool
}

variable "chart_version" {
  description = "Vault Helm chart のバージョン"
  type        = string
}

variable "unseal" {
  description = "Vault Auto-unseal 設定。呼び出し元が platform.unseal（契約①。Azure は未対応のためクラウドの KMS/Key Vault 情報から直接組み立てる）からそのまま渡す（素通し）。config のキーは charts/vault/values-{seal_type}.yaml と charts/vault/seal-{seal_type}.hcl.tftpl（HA の raft の config に差し込む seal スタンザ。無い seal_type では HA を使えない）のプレースホルダ名（小文字）とそのまま一致させること。seal_type は values-{seal_type}.yaml というファイル名にそのまま使われるため、未知の値は templatefile がファイル不在で plan エラーにする（クラウドを列挙しないため、ここでは値を列挙しない）。"

  type = object({
    seal_type = string      # Vault seal スタンザ名。charts/vault/values-{seal_type}.yaml が存在すること
    config    = map(string) # seal_type が要求するキーのみ（小文字。テンプレート側のプレースホルダ名と一致させる）
  })
}

variable "service_account_annotations" {
  description = "Vault Pod の ServiceAccount に付与するアノテーション。クラウドプロバイダーの Workload Identity 設定に使用する（例: AWS IRSA の eks.amazonaws.com/role-arn, GCP Workload Identity の iam.gke.io/gcp-service-account, Azure Workload Identity の azure.workload.identity/client-id）。Vault は3つの seal_type すべてでクラウド KMS への認証に workload identity を要求するため、空 map は許容しない（意図的な無効化は存在しない）。"
  type        = map(string)

  validation {
    condition     = length(var.service_account_annotations) > 0
    error_message = "Vault は3つの seal_type すべてでクラウド KMS への認証に workload identity を要求する。annotation 不要という状態は存在しない。"
  }
}

variable "pod_labels" {
  description = "Vault の Pod に付与する追加ラベル。Kyverno require-labels の team / env と、Azure Workload Identity の azure.workload.identity/use（server だけに付ける）。app はモジュールが付ける。"
  type        = map(string)
  default     = {}
}

variable "storage_class" {
  description = "Vault データ永続化ボリュームの StorageClass。クラウドごとに識別子が異なるため、呼び出し元が platform.storage_class（契約①）またはクラウド固有値から渡す。"
  type        = string
}

variable "eso_helm_release_id" {
  description = "ESO の helm_release リソースの id。ClusterSecretStore 作成前に ESO CRD のインストール完了を保証するために使用する。"
  type        = string
  default     = ""
}

variable "kubeconfig_path" {
  description = "ClusterSecretStoreのkubectl applyに使用するkubeconfigファイルのパス。呼び出し元で生成して渡す。"
  type        = string
}

variable "secret_store_name" {
  description = "このモジュールが作成する ClusterSecretStore の名前。ExternalSecret を作成する各モジュール（keycloak, scalardb, scalardb-analytics, monitoring, kong-konnect）には呼び出し元から module.kubernetes_vault.secret_store_name を渡すこと。Terraform 管理外で同名をハードコードしている箇所（kubernetes/test/kong/e2e-test-secret.yaml、kubernetes/test/kong/components/konnect/konnect-auth.yaml、kubernetes/staging/base/onboarding/dummy-backend/externalsecret.yaml、scripts/disaster-recovery.sh）があるため、変更する場合はそれらも合わせて更新すること。"
  type        = string
  default     = "vault-backend"

  validation {
    condition     = can(regex("^[a-z0-9]([-a-z0-9]*[a-z0-9])?$", var.secret_store_name))
    error_message = "secret_store_name は RFC1123 準拠の名前（小文字英数字とハイフン）である必要があります。"
  }
}

variable "vault_kubernetes_auth_backend_path" {
  description = "ClusterSecretStore の auth.kubernetes.mountPath に使う Kubernetes auth method の mount path。module.vault が定義済みの環境では module.vault.kubernetes_auth_backend_path を渡すこと。既定値の \"kubernetes\" は vault_auth_backend.kubernetes の type から決まる規定値と一致させたもの。module.vault が module.kubernetes_vault に depends_on している環境（staging）では、逆方向にこの出力を参照すると循環依存になるため既定値のまま使う。"
  type        = string
  default     = "kubernetes"
}

variable "allowed_namespaces" {
  description = "ClusterSecretStore を参照できる namespace のリスト。ESO の spec.conditions は未設定だと全 namespace から参照可能になるため、ExternalSecret を置く namespace を明示して絞る。空リストを渡すと conditions を出力せず ESO の既定（無制限）のままになる。現状 aws/staging と aws/test と gcp/test で絞っている。azure/test は ExternalSecret を宣言するモジュール（keycloak/monitoring/scalardb/scalardb-analytics）を呼んでいるが未対応で、aws/test と同じ全 namespace 開放の状態が残っている。"
  type        = list(string)
  default     = []
}

variable "extra_values_files" {
  description = "追加の環境固有 Helm values ファイルパスのリスト。基本値の上に重ねて適用される。このモジュールは values-{unseal.seal_type}.yaml を常に適用するため、staging / production ではその設定（HA 化等）を上書きするファイルを必ず指定すること。unseal.config の各キーと、seal-{unseal.seal_type}.hcl.tftpl を描画した seal_stanza が templatefile() で渡される。server.ha.raft.config には seal を直書きせず $${indent(8, seal_stanza)} で受けること（直書きや seal の欠落は helm_release の precondition が plan で止める）。"
  type        = list(string)
  default     = []
}
