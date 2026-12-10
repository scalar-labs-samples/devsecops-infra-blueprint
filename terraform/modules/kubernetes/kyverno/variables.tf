variable "enabled" {
  description = "Kyvernoをインストールするか"
  type        = bool
  default     = true
}

variable "chart_version" {
  description = "Kyverno Helm chart バージョン"
  type        = string
}

variable "image_pull_secret_name" {
  description = "verify-image-signature がレジストリから manifest を取得するときに使う dockerconfigjson Secret 名（kyverno namespace 内）。空文字なら chart の既定どおり --imagePullSecrets を渡さない。Secret 実体は modules/kubernetes/kyverno-registry-credentials が作るため、そちらを有効化していないのに名前を渡すと存在しない Secret を参照することになる。"
  type        = string
  default     = ""
}

variable "allowed_images" {
  description = "Pod起動を許可するコンテナイメージの一覧（完全一致）。PolicyException で restrict-image-allowlist を外したもの（policies/exceptions/）には適用されない。"
  type        = list(string)
}

variable "system_namespaces" {
  description = "Kyverno ポリシーの対象外とする Namespace 一覧。require-labels / restrict-image-allowlist / verify-image-signature / restrict-service-type に適用。この変数は廃止した。aws/test・aws/staging・gcp/test は空（既定）で、インフラ系チャートは pod_labels でラベルを付け、非 ClusterIP の Service や特権が要るものは policies/exceptions/ の PolicyException で外す。pod_labels も例外も入れていない azure/test だけが列挙したまま（Azure の再開時に、Azure の issue で整理する）。空なら除外を付けない。"
  type        = list(string)
  default     = []
}

variable "privileged_namespaces" {
  description = "Pod Security のポリシー（disallow-privileged-containers / disallow-host-namespaces と policies/pod-security-baseline の 10 本）を適用しない Namespace 一覧。この変数は廃止した。aws/test・aws/staging・gcp/test は空（既定）で、特権が要るものは policies/exceptions/ の PolicyException で外す。azure/test だけが列挙したまま（Azure の再開時に整理する）。空なら除外を付けない。"
  type        = list(string)
  default     = []
}

variable "node_provisioner" {
  description = "ノード供給方式。null（既定）ならノードプール向けの 4 本（inject-app-pool-scheduling / inject-scalar-pool-scheduling / protect-batch-from-disruption / require-resource-limits-pool-workloads）を作らない。指定すると 4 本を作り、対象は namespace のラベル example.io/node-pool（app または scalar）で決まる（ラベルの無い namespace には何も効かない）。protect-batch-from-disruption が Job/CronJob に付ける annotation もここで選ぶ。karpenter: karpenter.sh/do-not-disrupt=true、cluster-autoscaler: cluster-autoscaler.kubernetes.io/safe-to-evict=false。"
  type        = string
  default     = null

  # 既定値を karpenter にしない。cluster autoscaler の環境が書き忘れたときに、効かない annotation が
  # エラーなく付くため。null は「ポリシーを生成しない環境」に限って許す。
  validation {
    condition     = var.node_provisioner == null || contains(["karpenter", "cluster-autoscaler"], coalesce(var.node_provisioner, "-"))
    error_message = "node_provisioner は karpenter か cluster-autoscaler にするか、ノードプール向けの 4 本を作らない環境では指定しない（null）こと。"
  }
}

variable "kubeconfig_path" {
  description = "kubectl apply（ClusterPolicy）に使用するkubeconfigファイルのパス。呼び出し元で生成して渡す。"
  type        = string
}

variable "extra_values_files" {
  description = "環境固有の Helm values ファイルパスのリスト（例: values-test.yaml, values-staging.yaml）"
  type        = list(string)
  default     = []
}

variable "base_domain" {
  description = "ホストベース公開のベースドメイン（例: staging.example.com）。HTTPRoute hostname 制限ポリシーで <namespace の example.io/subdomain ラベル>.<base_domain> と突き合わせる。空文字なら HTTPRoute ガードレールポリシーを生成しない（ホストベース未導入の環境）。"
  type        = string
  default     = ""
}

variable "policy_failure_actions" {
  description = "failureAction を上書きするマップ。キーは \"<ポリシー名>\"（そのポリシーの全 rule）か \"<ポリシー名>/<rule名>\"（その rule のみ）。両方が該当する場合は rule 指定が勝つ。指定しない rule は main.tf の policy_failure_action_defaults の値になる。ValidatingPolicy はポリシー名だけで指定し、Audit は validationActions [Audit]、Enforce は [Deny] になる。ValidatingPolicy の既定は Audit で、止めたいものはこのマップで Enforce にする。ただし以前の作業で消した旧型 ClusterPolicy を置き換えた 8 本と、ClusterPolicy から移した require-resource-limits-pool-workloads（main.tf の validating_policies_enforced_by_default）は既定が Enforce で、緩めるならこのマップで Audit にする。新規ポリシーを Audit で段階導入する場合と、環境ごとに強度を変える場合の両方に使う。"
  type        = map(string)
  default     = {}

  validation {
    condition     = alltrue([for v in values(var.policy_failure_actions) : contains(["Audit", "Enforce"], v)])
    error_message = "policy_failure_actions の値は Audit または Enforce にすること。"
  }
}

variable "pod_labels" {
  description = "Pod に付けるラベル（Kyverno require-labels の team / env）。app はモジュールが付ける。"
  type        = map(string)
  default     = {}
}

variable "policy_exceptions" {
  description = "この環境に入れる PolicyException の名前（terraform/policies/exceptions/ のファイル名から .yaml を除いたもの）。例外は namespace 名とラベルで決まるので、その環境で動いているものの例外だけを入れる（無いツールの例外を入れると、同じ名前の namespace を作るだけで外れる）。除外リスト（system_namespaces / privileged_namespaces。azure/test だけに残る）にある namespace では効かない。新しい環境では、クラウドが入れる namespace の例外（eks-managed-namespaces / gke-managed-namespaces）を入れること（入れないと kube-system 等の Pod が Pod Security に拒否され得る）。ここに無い例外は apply で kyverno namespace から消す（kubectl apply は prune しないため）。既定 [] は「例外を 1 件も置かない」意味で、policies/exceptions/ の全件が削除の対象になる。"
  type        = list(string)
  default     = []
}

variable "audit_exceptions" {
  description = "PolicyException の名前（policy_exceptions に入れているもの）のうち、免除している範囲に Audit だけで当てるもの。例外は残したまま、その例外の policyRefs の各ポリシーを、matchConditions の namespace だけに当たる Audit 専用の写し（<名前>-exempt-audit）にして作る。写しは例外が効かない名前なので、例外で skip される Pod も PolicyReport に pass / fail で残る。Pod は止めない（validationActions は常に Audit。policy_failure_actions は効かない）。免除の絞り込みの前に、何が引っかかるかを見るためのもの。対象は policyRefs が policies/pod-security-baseline/ と policies/checks/ のポリシーだけの例外で、namespace は matchConditions の式の中の引用符つきの名前から取る。既定 [] は写しを作らない。"
  type        = list(string)
  default     = []
}
