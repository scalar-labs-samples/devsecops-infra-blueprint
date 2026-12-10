locals {
  # 呼び出し側が RBAC 等で同じ namespace を指すときは output "namespace" を参照する。
  namespace = "kyverno"
}

resource "kubernetes_namespace" "this" {
  count = var.enabled ? 1 : 0

  metadata {
    name = local.namespace
  }
}

locals {
  # Secret を作るモジュールを有効化していない環境で名前だけ渡すと、Kyverno が存在しない
  # Secret を参照して image 検証が error になる。名前が空のときは値ごと渡さない。
  image_pull_secret_values = var.image_pull_secret_name != "" ? [
    yamlencode({ existingImagePullSecrets = [var.image_pull_secret_name] })
  ] : []

  # PolicyException。chart 既定は無効。受け付ける namespace を kyverno に限り、
  # アプリの namespace に例外を置いてポリシーを外せないようにする（空文字だと全 namespace で効く。実測）。
  policy_exception_values = [
    yamlencode({ features = { policyExceptions = { enabled = true, namespace = local.namespace } } })
  ]

  # 明示指定で全経路を kyverno namespace の Secret に揃える。Pod 側 imagePullSecrets があると、
  # 1.18.2 はそちらを使って認証に失敗した（実測）。1.19.1 は Pod 側の Secret を読めなければ飛ばすが、
  # 明示指定が無いとグローバル資格情報に戻らず匿名で pull する（ソースで確認）。
  # プレーン名は kyverno namespace で解決される。namespace/name 記法は 1.18.2 で解決されなかったので使わない。
  image_registry_credentials = var.image_pull_secret_name != "" ? {
    imageRegistryCredentials = { secrets = [var.image_pull_secret_name] }
  } : {}
}

resource "helm_release" "this" {
  count = var.enabled ? 1 : 0

  name       = "kyverno"
  repository = "https://kyverno.github.io/kyverno/"
  chart      = "kyverno"
  namespace  = kubernetes_namespace.this[0].metadata[0].name
  version    = var.chart_version

  atomic          = true
  cleanup_on_fail = true
  timeout         = 600

  values = concat(
    [file("${path.module}/../../../charts/kyverno/values.yaml")],
    [for f in var.extra_values_files : file(f)],
    local.image_pull_secret_values,
    local.policy_exception_values,
    # customLabels は 4 つのコントローラに付く。helm フックの Job は別のキー。
    [yamlencode({
      customLabels    = merge({ app = "kyverno" }, var.pod_labels)
      webhooksCleanup = { podLabels = merge({ app = "kyverno-webhooks-cleanup" }, var.pod_labels) }
      crds            = { migration = { podLabels = merge({ app = "kyverno-migrate-resources" }, var.pod_labels) } }
    })]
  )

  # namespace 参照で暗黙依存が確立されているが、意図を明示するため残す
  depends_on = [kubernetes_namespace.this]
}

# ============================================================
# ノードプール（app / scalar）向けポリシー 4 本（→）
#
# 対象の namespace は、Terraform のリストではなく namespace のラベル example.io/node-pool（app または scalar）で決める。
# namespace にラベルが付くと、nodeSelector / toleration の注入・resource limits の検査・
# Job / CronJob の退避の抑止が効く（SRE への設定追加の依頼は要らない）。ラベルは貼れること自体が配置の権限なので、
# 付けるのはプラットフォーム側（Terraform と、onboarding project の Argo CD）だけで、アプリ側の配布経路には通さない。除外リスト（system_namespaces / privileged_namespaces）とは別軸
# （「どのノードプールに乗るか」であり除外リストではない）。
#
# 生成条件は var.node_provisioner が null でないこと（null の環境は 4 本とも作らない）。ノード供給方式
# （Karpenter / cluster autoscaler）で変わるのは protect-batch-from-disruption が付ける annotation だけ。
# ラベルの無い namespace には何も効かない。ラベルは各 module（kong / scalardb など）か、Argo CD の
# managedNamespaceMetadata が付ける。
#
# MutatingPolicy 3 本は failurePolicy: Fail。Kyverno の webhook が応答しない間は、ラベルのある namespace
# （staging は kong・scalardb・scalardb-analytics・scalar-manager・app）の Pod と Job が作れない。それでも Fail にするのは、
# 注入が抜けた Pod は workload-type の nodeSelector / toleration を持たず、別のプールに載ったり Pending になったりして、
# 気づきにくい配置ずれになるため。旧 ClusterPolicy も chart の既定（Fail）で動いており、webhooksFailurePolicy: Ignore は
# chart に無いキーで no-op だった（charts/kyverno/values-staging.yaml の冒頭）。staging の admission controller は 2 replica
# （required anti-affinity）で、1 台の停止では止まらない。test は replica 1 で、ラベルを付けた namespace が増えるほど
# 停止の影響が広がる。止まったときの外し方は policies/README.md の「ノードプール向けの 4 本の対象」。
# ============================================================
locals {
  # rule-level の failureAction の既定値。キーは "<ポリシー名>/<rule名>"。
  # spec.validationFailureAction は未指定のまま（下部の null_resource のコメント参照）。
  policy_failure_action_defaults = {
    "verify-image-signature/verify-image-signature" = "Audit"
  }

  # 上書きは「ポリシー名だけ」でも「<ポリシー名>/<rule名>」でも書ける。
  # 同じ rule に両方が効く場合は rule 指定が勝つ（狭い方を優先）。
  failure_action = {
    for key, default_action in local.policy_failure_action_defaults :
    key => try(
      var.policy_failure_actions[key],
      var.policy_failure_actions[split("/", key)[0]],
      default_action
    )
  }

  # ValidatingPolicy には rule が無いので、キーはポリシー名だけ。
  # 既定は Audit。環境ごとに PolicyReport の fail が 0 になったものを tfvars で Enforce に上げる。
  # ただし旧型 ClusterPolicy（既定 Enforce）を置き換えた 9 本は既定も Enforce のままにする
  # （9 本目の require-resource-limits-pool-workloads は で置き換えた。旧型は staging で違反ゼロを確認済みだった）。
  # Audit にすると、tfvars に書き忘れた新しい環境で何も止まらず、plan も通る。緩める環境は tfvars で Audit と書く。
  # retired_cluster_policies とは別に持つ（あちらは v1.20 で空にするので、結ぶと既定が黙って Audit に戻る）。
  # base_domain が空で作らない HTTPRoute 系・node_provisioner が null で作らない pool 系も含める（キーの一覧を環境で変えない）。
  validating_policies_enforced_by_default = [
    "disallow-host-namespaces",
    "disallow-privileged-containers",
    "require-httproute-auth-plugin",
    "require-httproute-ip-restriction",
    "require-labels",
    "require-resource-limits-pool-workloads",
    "restrict-httproute-hostname",
    "restrict-image-allowlist",
    "restrict-service-type",
  ]
  validating_policy_action_defaults = {
    for p in concat(local.pod_security_policies, local.check_policies, local.httproute_validating_policy_files, local.kong_validating_policy_files, local.pool_validating_policy_files) :
    p.metadata.name => contains(local.validating_policies_enforced_by_default, p.metadata.name) ? "Enforce" : "Audit"
  }
  validating_policy_action = {
    for name, default_action in local.validating_policy_action_defaults :
    name => lookup(var.policy_failure_actions, name, default_action)
  }

  # precondition のエラーメッセージ用。指定可能なキーの一覧。
  valid_failure_action_keys = distinct(concat(
    keys(local.policy_failure_action_defaults),
    [for key in keys(local.policy_failure_action_defaults) : split("/", key)[0]],
    keys(local.validating_policy_action_defaults)
  ))

  # node_provisioner が null の環境（aws/test・azure/test）は 4 本とも作らない。
  pool_policies_enabled = var.node_provisioner != null

  # 対象の namespace を選ぶラベル。各 module（kong / scalardb など）・Argo CD の managedNamespaceMetadata・
  # policies/pool-workloads/ のファイル・tests の values.yaml が同じキーと値を使う（変えるときは全部）。
  node_pool_label_key = "example.io/node-pool"
  node_pools          = ["app", "scalar"]

  # Job / CronJob をノードの縮退から守る annotation と、ポリシーの description。キーと値はノード供給方式ごとに違う。
  # Karpenter の値は より前のポリシーと同じ。
  # scripts/manifests/k6-job.yaml が自前で付ける annotation と同じキー（変えるときは両方）。
  disruption_protections = {
    "karpenter" = {
      title       = "Karpenter disruption からのバッチ処理保護"
      annotation  = { "karpenter.sh/do-not-disrupt" = "true" }
      description = "example.io/node-pool ラベルのある namespace の Job/CronJob に karpenter.sh/do-not-disrupt を自動付与し、Karpenter の consolidation による中断を防ぐ。常駐 Pod は対象外（終わらない Pod に付けると expire・drift の入れ替えが永久に止まる）。"
    }
    "cluster-autoscaler" = {
      title       = "cluster autoscaler のスケールインからのバッチ処理保護"
      annotation  = { "cluster-autoscaler.kubernetes.io/safe-to-evict" = "false" }
      description = "example.io/node-pool ラベルのある namespace の Job/CronJob に cluster-autoscaler.kubernetes.io/safe-to-evict を自動付与し、cluster autoscaler のスケールインによる退避を防ぐ（マネージドノードプールの自動アップグレード・自動修復・Spot / Preemptible の回収による drain は止められない）。常駐 Pod は対象外（PDB で守る）。"
    }
  }
  # node_provisioner が null になるのは 4 本を作らない環境だけ。そのときも下の pool_mutating_policies の要素は
  # 評価されるので、使われない空の値を置く。
  disruption_protection = (
    var.node_provisioner == null
    ? { title = "", annotation = tomap({}), description = "" }
    : local.disruption_protections[var.node_provisioner]
  )
  disruption_protection_annotation = local.disruption_protection.annotation
  # annotation は 1 つだけ（上の表）。JSONPatch の path では キー中の / を ~1 に書く（RFC 6901）。
  disruption_protection_key   = length(local.disruption_protection_annotation) == 1 ? keys(local.disruption_protection_annotation)[0] : ""
  disruption_protection_value = length(local.disruption_protection_annotation) == 1 ? values(local.disruption_protection_annotation)[0] : ""

  # nodeSelector と toleration を注入する MutatingPolicy。app と scalar で値だけが違うので 1 つの式から作る。
  # JSONPatch で書く（ApplyConfiguration は kyverno apply で黙って何も変えなかった。v1.19.1 の CLI で実測）。
  # nodeSelector は workload-type を上書きする（旧型の patchStrategicMerge と同じ）。tolerations は
  # 既存を残して、同じ toleration が無いときだけ末尾に足す（旧型の patchesJson6902 + precondition と同じ）。
  # どちらも欠けている場合は親ごと作る（JSONPatch の add は親が無いと失敗する）。
  pool_scheduling_policies = [
    for pool in local.node_pools : {
      apiVersion = "policies.kyverno.io/v1"
      kind       = "MutatingPolicy"
      metadata = {
        name = "inject-${pool}-pool-scheduling"
        annotations = {
          "policies.kyverno.io/title"       = "${pool} プール向けスケジューリング設定の自動注入"
          "policies.kyverno.io/category"    = "Scheduling"
          "policies.kyverno.io/severity"    = "low"
          "policies.kyverno.io/description" = "namespace のラベル ${local.node_pool_label_key}: ${pool} の Pod に nodeSelector(workload-type: ${pool}) と toleration を自動付与し、${pool} プールへの配置漏れを防ぐ。"
        }
      }
      spec = {
        failurePolicy = "Fail"
        matchConstraints = {
          namespaceSelector = {
            matchLabels = { (local.node_pool_label_key) = pool }
          }
          resourceRules = [{
            apiGroups   = [""]
            apiVersions = ["v1"]
            operations  = ["CREATE"]
            resources   = ["pods"]
          }]
        }
        mutations = [{
          patchType = "JSONPatch"
          jsonPatch = {
            expression = join(" ", [
              "(has(object.spec.nodeSelector) ? [] : [JSONPatch{op: 'add', path: '/spec/nodeSelector', value: {}}])",
              "+ [JSONPatch{op: 'add', path: '/spec/nodeSelector/workload-type', value: '${pool}'}]",
              "+ (has(object.spec.tolerations)",
              "? (object.spec.tolerations.exists(t, t.?key.orValue('') == 'workload-type' && t.?value.orValue('') == '${pool}')",
              "? [] : [JSONPatch{op: 'add', path: '/spec/tolerations/-', value: {'key': 'workload-type', 'operator': 'Equal', 'value': '${pool}', 'effect': 'NoSchedule'}}])",
              ": [JSONPatch{op: 'add', path: '/spec/tolerations', value: [{'key': 'workload-type', 'operator': 'Equal', 'value': '${pool}', 'effect': 'NoSchedule'}]}])",
            ])
          }
        }]
      }
    }
  ]

  # Job / CronJob の Pod テンプレートに退避を抑止する annotation を付ける MutatingPolicy。
  # Job は CREATE だけ（テンプレートは作成後に変えられず、UPDATE で足すと拒否される）。CronJob は UPDATE でも付ける。
  # 常駐 Pod には付けない。テンプレートの metadata / annotations が欠けているときは親ごと作る。
  pool_batch_protection_policy = {
    apiVersion = "policies.kyverno.io/v1"
    kind       = "MutatingPolicy"
    metadata = {
      name = "protect-batch-from-disruption"
      annotations = {
        "policies.kyverno.io/title"       = local.disruption_protection.title
        "policies.kyverno.io/category"    = "Scheduling"
        "policies.kyverno.io/severity"    = "low"
        "policies.kyverno.io/description" = local.disruption_protection.description
      }
    }
    spec = {
      failurePolicy = "Fail"
      matchConstraints = {
        namespaceSelector = {
          matchExpressions = [{
            key      = local.node_pool_label_key
            operator = "In"
            values   = local.node_pools
          }]
        }
        resourceRules = [
          {
            apiGroups   = ["batch"]
            apiVersions = ["v1"]
            operations  = ["CREATE"]
            resources   = ["jobs"]
          },
          {
            apiGroups   = ["batch"]
            apiVersions = ["v1"]
            operations  = ["CREATE", "UPDATE"]
            resources   = ["cronjobs"]
          },
        ]
      }
      variables = [
        { name = "tmpl", expression = "object.kind == 'Job' ? object.spec.template : object.spec.jobTemplate.spec.template" },
        { name = "base", expression = "object.kind == 'Job' ? '/spec/template' : '/spec/jobTemplate/spec/template'" },
      ]
      mutations = [{
        patchType = "JSONPatch"
        jsonPatch = {
          expression = join(" ", [
            "has(variables.tmpl.metadata)",
            "? (has(variables.tmpl.metadata.annotations)",
            "? [JSONPatch{op: 'add', path: variables.base + '/metadata/annotations/${replace(local.disruption_protection_key, "/", "~1")}', value: '${local.disruption_protection_value}'}]",
            ": [JSONPatch{op: 'add', path: variables.base + '/metadata/annotations', value: {'${local.disruption_protection_key}': '${local.disruption_protection_value}'}}])",
            ": [JSONPatch{op: 'add', path: variables.base + '/metadata', value: {'annotations': {'${local.disruption_protection_key}': '${local.disruption_protection_value}'}}}]",
          ])
        }
      }]
    }
  }

  # requests / limits の検査は ValidatingPolicy で policies/pool-workloads/ にある。
  # ここで作るのは MutatingPolicy 3 本（inject-app-pool-scheduling・inject-scalar-pool-scheduling・protect-batch-from-disruption）。
  #
  # MutatingPolicy は対象リソースの権限を要求し、足りないと status が RBACPermissionsGranted: False・ready=false になって
  # apply の kubectl wait（120 秒）で落ちる（kyverno:view-httproutes と同じ）。権限はポリシーの作成時にだけ確かめられ、
  # 集約は非同期なので、この ClusterRole は -ephemeral の権限と同じく ephemeral_containers_rbac に入れ、ポリシーより先に
  # apply して 3 つのコントローラの ClusterRole に集約されるのを待つ（policy_apply_script）。jobs・cronjobs は Kyverno の
  # 既定の集約に入っているか未確認なので、足して確実にする（読み取りだけで、既にあれば何も変わらない）。
  pool_rbac = {
    apiVersion = "rbac.authorization.k8s.io/v1"
    kind       = "ClusterRole"
    metadata = {
      name   = "kyverno:view-pool-workloads"
      labels = local.kyverno_rbac_aggregate_labels
    }
    rules = [
      { apiGroups = [""], resources = ["pods"], verbs = ["get", "list", "watch"] },
      { apiGroups = ["batch"], resources = ["jobs", "cronjobs"], verbs = ["get", "list", "watch"] },
    ]
  }
  pool_mutating_policies = [for p in concat(local.pool_scheduling_policies, [local.pool_batch_protection_policy]) : p if local.pool_policies_enabled]
}

locals {
  # Kong のプラグインの上書きを止める ValidatingPolicy（policies/kong/）の評価に要る ClusterRole。
  # background / reports コントローラに KongPlugin・KongClusterPlugin の読み取りを集約付与する。無いと Audit で
  # 既存のプラグインの PolicyReport が生成されない（kyverno:view-httproutes と同じ理由）。
  # base_domain では分けない（ポリシー自体が常に作られる）。ClusterRole はポリシーより前に apply される。
  kong_plugin_policies = [{
    apiVersion = "rbac.authorization.k8s.io/v1"
    kind       = "ClusterRole"
    metadata = {
      name   = "kyverno:view-kong-plugins"
      labels = local.kyverno_rbac_aggregate_labels
    }
    rules = [{
      apiGroups = ["configuration.konghq.com"]
      resources = ["kongplugins", "kongclusterplugins"]
      verbs     = ["get", "list", "watch"]
    }]
  }]
}

locals {
  # HTTPRoute 向け（ホストベース公開時=base_domain 設定時のみ生成。test 等では空）。
  # 検査する 3 本は ValidatingPolicy で terraform/policies/httproute/ にある。
  # ここに残るのは、その評価に要る ClusterRole と、hostname を注入する MutatingPolicy。
  # 注: 現状 1 namespace = 1 サブドメインを前提（example.io/subdomain は単一値）。1 ns で複数
  #     サブドメインを公開する場合は複数値対応が必要。
  httproute_policies = [for p in [
    {
      apiVersion = "rbac.authorization.k8s.io/v1"
      kind       = "ClusterRole"
      metadata = {
        name = "kyverno:view-httproutes"
        # background/reports コントローラに HTTPRoute の読み取りを集約付与。これが無いと
        # Audit モードで HTTPRoute の policyreport が生成されない（minikube 検証で apply 時の
        # 権限警告を確認）。
        #
        # admission も足す理由: MutatingPolicy（inject-httproute-hostname）の status が
        # RBACPermissionsGranted: False になる（mutation 自体は動くが reporting が欠ける）。
        # ClusterPolicy の admission は受信リクエストを直接見るため list 権限は不要だが、
        # MutatingPolicy は対象リソースの権限を要求する。
        labels = local.kyverno_rbac_aggregate_labels
      }
      rules = [{
        apiGroups = ["gateway.networking.k8s.io"]
        resources = ["httproutes"]
        verbs     = ["get", "list", "watch"]
      }]
    },
    # HTTPRoute の hostnames を namespace の example.io/subdomain ラベルから注入する。
    #
    # base_domain が環境ごとに違うのに、アプリの k8s/ は test と staging で同一ディレクトリで
    # 環境別 overlay を前提にしていない（test は kubectl apply -f k8s/ か、kustomization.yaml が
    # あれば -k だがタグの差し替えだけ。staging は ArgoCD の kustomize）。アプリが環境ごとに
    # hostname を変える手段が無いため、注入する。
    #
    # restrict-httproute-hostname（validate）は詐称を「弾く」が、こちらは「正す」。
    # アプリは hostnames を書かなくてよく、書いても正しい値に上書きされる（実測）。
    # mutating は validating より先に動くので、example.io/subdomain のある namespace では
    # restrict-httproute-hostname は直した後の値を見て常に pass になる。あちらはこの注入が
    # 効かないとき（ラベルが無い・このポリシーが無い）の守り（3 環境で実測）。
    # hostname は本来「割り当て」＝権限なので、アプリに書かせない方が所有境界としても正しい。
    {
      apiVersion = "policies.kyverno.io/v1"
      kind       = "MutatingPolicy"
      metadata = {
        name = "inject-httproute-hostname"
        annotations = {
          "policies.kyverno.io/title"       = "HTTPRoute の hostname を割り当てサブドメインから注入"
          "policies.kyverno.io/category"    = "Kong Gateway"
          "policies.kyverno.io/severity"    = "high"
          "policies.kyverno.io/description" = "namespace の example.io/subdomain ラベルから <subdomain>.<base_domain> を HTTPRoute の hostnames に注入する。アプリ側は hostnames を書かない（書いても上書きされる）。"
        }
      }
      spec = {
        failurePolicy = "Fail"
        matchConstraints = {
          # ⚠️ namespaceObject は matchConditions では使えない（null になる）ため、
          # 「割り当てサブドメインを持つ namespace のみ」の絞り込みはここで行う。
          # matchConditions でガードするとラベルの無い namespace が no such key で deny される。
          namespaceSelector = {
            matchExpressions = [{
              key      = "example.io/subdomain"
              operator = "Exists"
            }]
          }
          resourceRules = [{
            apiGroups   = ["gateway.networking.k8s.io"]
            apiVersions = ["v1"]
            operations  = ["CREATE", "UPDATE"]
            resources   = ["httproutes"]
          }]
        }
        mutations = [{
          # ⚠️ patchType: ApplyConfiguration は CRD では型解決が働かず「無変更で成功」する。
          # エラーにならないため気付けない。JSONPatch を使うこと（実測）。
          patchType = "JSONPatch"
          jsonPatch = {
            expression = "[JSONPatch{op: \"add\", path: \"/spec/hostnames\", value: [namespaceObject.metadata.labels['example.io/subdomain'] + '.' + '${var.base_domain}']}]"
          }
        }]
      }
    }
    # base_domain を "" に戻しても適用は kubectl apply（prune 無し）のため、クラスタ上の
    # ValidatingPolicy 3 本・MutatingPolicy・ClusterRole は残る。teardown 時は手動 delete が必要（末尾の注記参照）。
  ] : p if var.base_domain != ""]
}

locals {
  # sort()しないと、要素は同じでも tfvars 内の記載順が変わるだけで
  # dynamic_policy_hash（kyverno_policies_manifestのハッシュ）が変化し、
  # 無駄な kubectl apply が走ってしまうため、埋め込む前に一度sortして並び順を固定する。
  sorted_allowed_images        = sort(var.allowed_images)
  sorted_system_namespaces     = sort(var.system_namespaces)
  sorted_privileged_namespaces = sort(var.privileged_namespaces)
  # 除外リストが空の環境は null にして、namespaceSelector を付けない（NotIn の values は空にできない）。
  system_namespaces_exclude     = length(local.sorted_system_namespaces) > 0 ? local.sorted_system_namespaces : null
  privileged_namespaces_exclude = length(local.sorted_privileged_namespaces) > 0 ? local.sorted_privileged_namespaces : null

  # 公式 pod-security-vpol/baseline。ファイルは無改変で置き、環境で変わる値だけここで上書きする。
  pod_security_policy_dir = "${path.module}/../../../policies/pod-security-baseline"
  pod_security_policies = [
    for f in sort(fileset(local.pod_security_policy_dir, "*.yaml")) :
    yamldecode(file("${local.pod_security_policy_dir}/${f}"))
  ]

  # `kubectl debug` の ephemeral container は pods/ephemeralcontainers サブリソースへの UPDATE で入る。公式の
  # resourceRules は `pods` だけで、サブリソースは webhook に届かず特権の ephemeral container が通る。
  # ファイルは無改変のまま、サブリソースだけを見る別のポリシー（<名前>-ephemeral）を作る。
  # 元のポリシーに rule を足さないのは、Kyverno の CanAutoGen が resourceRules が 1 要素（pods だけ）でないと
  # autogen しないため（v1.19.1 pkg/cel/autogen/support.go）。足すと 10 本とも Deployment 等を止めなくなる。
  # サブリソースの UPDATE でも object は Pod 全体。ephemeralContainers を式に含む 7 本は追加したコンテナを検査し、
  # 含まない 3 本（host-namespaces・host-path・sysctls）は Pod 側の spec をそのまま評価する。
  # 例外の policyRefs は元の名前だけを指すので、例外で通っている Pod にも ephemeral container は足せない（意図どおり）。
  # このポリシーを外しても kyverno test（素の Pod を式で評価するだけ）は落ちない。効いているかは apply 後に dry-run で見る。
  ephemeral_containers_rule = {
    apiGroups   = [""]
    apiVersions = ["v1"]
    operations  = ["UPDATE"]
    resources   = ["pods/ephemeralcontainers"]
  }
  pod_security_ephemeral_policies = [
    for p in local.pod_security_policies : merge(p, {
      metadata = merge(p.metadata, {
        name = "${p.metadata.name}-ephemeral"
        annotations = merge(try(p.metadata.annotations, {}), {
          "example.io/rbac-revision" = substr(sha256(jsonencode(local.ephemeral_containers_rbac)), 0, 12)
        })
      })
      spec = merge(p.spec, {
        matchConstraints = merge(p.spec.matchConstraints, {
          resourceRules = [local.ephemeral_containers_rule]
        })
      })
    })
  ]

  # autogen の既定値はドキュメントに無いので、1.19.1 の既定と同じ 6 種を明示する。
  pod_controllers = ["cronjobs", "daemonsets", "deployments", "jobs", "replicasets", "statefulsets"]

  # 自作の検査ポリシー。環境で変わる値は spec.variables の式を置き換える。
  check_policy_dir = "${path.module}/../../../policies/checks"
  check_policies = [
    for f in sort(fileset(local.check_policy_dir, "*.yaml")) :
    yamldecode(file("${local.check_policy_dir}/${f}"))
  ]
  httproute_policy_dir = "${path.module}/../../../policies/httproute"
  httproute_validating_policy_files = [
    for f in sort(fileset(local.httproute_policy_dir, "*.yaml")) :
    yamldecode(file("${local.httproute_policy_dir}/${f}"))
  ]
  # Kong のプラグインの上書きを止める検査。HTTPRoute 系と違い base_domain で作る・作らないを分けない
  # （Kong のグローバルなプラグインは base_domain の無い test にも入る）。対象は KongPlugin（namespace）と
  # KongClusterPlugin（cluster）なので namespaceSelector も除外リストも使わない。
  kong_policy_dir = "${path.module}/../../../policies/kong"
  kong_validating_policy_files = [
    for f in sort(fileset(local.kong_policy_dir, "*.yaml")) :
    yamldecode(file("${local.kong_policy_dir}/${f}"))
  ]

  # ノードプール向けの検査（requests / limits の必須化）。node_provisioner が null の環境では作らない。
  # 対象の namespace はファイルの namespaceSelector（example.io/node-pool ラベル）で選び、除外リストは使わない。
  pool_policy_dir = "${path.module}/../../../policies/pool-workloads"
  pool_validating_policy_files = [
    for f in sort(fileset(local.pool_policy_dir, "*.yaml")) :
    yamldecode(file("${local.pool_policy_dir}/${f}"))
  ]

  # 新型ポリシーの例外。chart の policyExceptions.namespace で kyverno ns の例外しか効かないので、
  # ファイルの metadata.namespace は kyverno に固定する（precondition で確かめる）。
  # 対象の namespace はファイルの matchConditions で指す。例外は namespace 名とラベルで決まるので、
  # その環境に無いツールの例外を入れると、同じ名前の namespace を作るだけで外れてしまう。
  # 入れるものは環境ごとに var.policy_exceptions で選ぶ。
  policy_exception_dir = "${path.module}/../../../policies/exceptions"
  policy_exception_files = {
    for f in fileset(local.policy_exception_dir, "*.yaml") :
    trimsuffix(f, ".yaml") => yamldecode(file("${local.policy_exception_dir}/${f}"))
  }
  unknown_policy_exception_names = setsubtract(var.policy_exceptions, keys(local.policy_exception_files))
  policy_exceptions = [
    for n in sort(distinct(var.policy_exceptions)) : local.policy_exception_files[n]
    if contains(keys(local.policy_exception_files), n)
  ]
  # policyRefs の名前を間違えると、その例外は黙って何も外さない。base_domain で作らない環境でも
  # ファイルはあるので、httproute/ も含めた全ファイルの名前と突き合わせる。
  validating_policy_file_names = [
    for p in concat(local.pod_security_policies, local.check_policies, local.httproute_validating_policy_files, local.kong_validating_policy_files, local.pool_validating_policy_files) : p.metadata.name
  ]
  # 選んでいない環境でも壊れたファイルに気づけるよう、全ファイルを見る。
  unknown_policy_exception_refs = flatten([
    for e in values(local.policy_exception_files) : [
      for r in e.spec.policyRefs : "${e.metadata.name}/${r.name}"
      if r.kind != "ValidatingPolicy" || !contains(local.validating_policy_file_names, r.name)
    ]
  ])
  misplaced_policy_exceptions = [
    for e in values(local.policy_exception_files) : e.metadata.name if try(e.metadata.namespace, "") != local.namespace
  ]
  # tfvars で選ぶ名前（ファイル名）と、クラスタで消すときの名前（metadata.name）を揃える。
  misnamed_policy_exception_files = [
    for n, e in local.policy_exception_files : "${n}.yaml" if e.metadata.name != n
  ]
  # 例外を足した経緯をたどれるよう、根拠の issue を annotation で必須にする。chart に依存する例外は
  # example.io/chart にも書き、chart を上げる MR で `grep -r example.io/chart` から見直す（必須にはしない）。
  policy_exceptions_without_issue = [
    for n, e in local.policy_exception_files : n if trimspace(try(e.metadata.annotations["example.io/issue"], "")) == ""
  ]
  # kubectl apply は prune しないので、tfvars から外しただけの例外はクラスタに残る。ツールを撤去した後も
  # 残ると、同じ名前の namespace とラベルを作るだけで外れる（選ぶ仕組みにした理由そのもの）。
  # 選んでいない例外は apply で消す。ファイルごと消した例外は名前が分からないので retired_policy_exceptions に足す
  # （名前をそこから外すのは、全環境で消えたことを確かめた後）。
  retired_policy_exceptions = []
  policy_exceptions_to_delete = sort(distinct(concat(
    tolist(setsubtract(keys(local.policy_exception_files), var.policy_exceptions)),
    local.retired_policy_exceptions,
  )))

  # jsonencode の結果はそのまま CEL のリテラルとして読める。
  validating_policy_variable_overrides = {
    "restrict-image-allowlist"    = { allowedImages = jsonencode(local.sorted_allowed_images) }
    "restrict-httproute-hostname" = { baseDomain = jsonencode(var.base_domain) }
  }
  # ファイル側で変数名が変わると置き換えが黙って外れ、テスト用の値で動くため precondition で止める。
  missing_variable_overrides = flatten([
    for name, vars in local.validating_policy_variable_overrides : [
      for v in keys(vars) : "${name}/${v}" if !contains(flatten([
        for p in concat(local.check_policies, local.httproute_validating_policy_files, local.pool_validating_policy_files) :
        [for pv in try(p.spec.variables, []) : "${p.metadata.name}/${pv.name}"]
      ]), "${name}/${v}")
    ]
  ])

  # 免除の範囲に Audit だけで当てる写し。例外（policy_exceptions）は残したまま、audit_exceptions の
  # 例外が免除しているポリシーを、免除している namespace だけに当たる別名（<名前>-exempt-audit）で作る。
  # 例外の policyRefs は元の名前だけを指すので写しには効かず、免除された Pod も PolicyReport に pass / fail で残る。
  # namespace は例外の matchConditions の式の中の引用符つきの名前から取る（tfvars に二重に書かない）。
  audit_exception_policy_refs = {
    for n in var.audit_exceptions : n => [for r in try(local.policy_exception_files[n].spec.policyRefs, []) : r.name]
  }
  audit_exception_namespaces = {
    for n in var.audit_exceptions : n => sort(distinct(flatten([
      for c in try(local.policy_exception_files[n].spec.matchConditions, []) : [for g in regexall("'([^']+)'", c.expression) : g[0]]
    ])))
  }
  audit_twin_namespaces = {
    for pname in distinct(flatten(values(local.audit_exception_policy_refs))) : pname => sort(distinct(flatten([
      for n in var.audit_exceptions : local.audit_exception_namespaces[n] if contains(local.audit_exception_policy_refs[n], pname)
    ])))
  }
  audit_twin_base_policies = [
    for p in concat(local.pod_security_policies, local.check_policies) : p if contains(keys(local.audit_twin_namespaces), p.metadata.name)
  ]
  audit_twin_policies = [
    for p in local.audit_twin_base_policies : merge(p, {
      metadata = merge(p.metadata, {
        name = "${p.metadata.name}-exempt-audit"
        annotations = merge(try(p.metadata.annotations, {}), {
          "example.io/audit-twin-of" = p.metadata.name
        })
      })
      spec = merge(p.spec, {
        matchConstraints = merge(p.spec.matchConstraints, {
          namespaceSelector = {
            matchExpressions = [{
              key      = "kubernetes.io/metadata.name"
              operator = "In"
              values   = local.audit_twin_namespaces[p.metadata.name]
            }]
          }
        })
      })
    })
  ]
  # kubectl apply は prune しないので、audit_exceptions から外した写し（や、例外の policyRefs から外したポリシーの写し）は
  # クラスタに残る。写しになりうる名前は、pod-security-baseline/ と checks/ の全ポリシーの <名前>-exempt-audit に限られるので、
  # そこから今作っているものを引いた残りを apply の最後で消す（候補は 0 本にならない。今は 13 本）。
  audit_twin_candidate_names = [for p in concat(local.pod_security_policies, local.check_policies) : "${p.metadata.name}-exempt-audit"]
  audit_twins_to_delete      = sort(tolist(setsubtract(local.audit_twin_candidate_names, [for p in local.audit_twin_policies : p.metadata.name])))

  # 写しにできないものがあると、免除されたまま何も見えない。plan で止める。
  audit_exception_problems = concat(
    [for n in var.audit_exceptions : "${n}: policy_exceptions に入っていないか、policies/exceptions/ に無い" if !contains(var.policy_exceptions, n) || !contains(keys(local.policy_exception_files), n)],
    # 式から引用符つきの名前を拾うので、ラベルなど namespace 以外の名前が混ざる式（falco など）は範囲を取り違える。
    # object.metadata.namespace in ['a', 'b', ...] だけの 1 条件に限る。
    [for n in var.audit_exceptions : "${n}: matchConditions が object.metadata.namespace in ['…', …] だけの 1 条件ではない（namespace の範囲を式から取れない）" if contains(keys(local.policy_exception_files), n) && !(
      length(local.policy_exception_files[n].spec.matchConditions) == 1 &&
      can(regex("^object\\.metadata\\.namespace in \\[(\\s*'[^']+'\\s*,?)+\\s*\\]\\s*$", local.policy_exception_files[n].spec.matchConditions[0].expression))
    )],
    # 元のポリシーは除外リスト（system_namespaces / privileged_namespaces）の namespace を評価しないが、写しは除外を付けない。
    # 重なると、元が見ていない namespace まで写しが fail を出し、「例外を外したら何で fail になるか」の観測が崩れる。
    [for n in var.audit_exceptions : "${n}: 範囲の namespace（${join(", ", sort(tolist(setintersection(toset(try(local.audit_exception_namespaces[n], [])), toset(concat(var.system_namespaces, var.privileged_namespaces))))))}）が system_namespaces / privileged_namespaces の除外リストと重なっている" if length(setintersection(toset(try(local.audit_exception_namespaces[n], [])), toset(concat(var.system_namespaces, var.privileged_namespaces)))) > 0],
    [for pname in keys(local.audit_twin_namespaces) : "policyRefs の ${pname} は policies/pod-security-baseline/ と policies/checks/ に無い" if !contains([for p in local.audit_twin_base_policies : p.metadata.name], pname)],
  )

  # exclude が null のもの（HTTPRoute 系・pool 系と、除外リストが空の環境）は namespaceSelector を足さない。HTTPRoute 系と
  # pool 系はファイルの namespaceSelector（ラベルで対象 ns を選ぶ）をそのまま使う。
  # action は policy_failure_actions を引く名前。-ephemeral は元のポリシーと同じ値にする（tfvars に 2 重に書かせない）。
  validating_policy_sources = concat(
    [for p in local.pod_security_policies : { policy = p, action = p.metadata.name, exclude = local.privileged_namespaces_exclude }],
    [for i, p in local.pod_security_ephemeral_policies : { policy = p, action = local.pod_security_policies[i].metadata.name, exclude = local.privileged_namespaces_exclude }],
    [for p in local.check_policies : { policy = p, action = p.metadata.name, exclude = local.system_namespaces_exclude }],
    [for p in local.httproute_validating_policy_files : { policy = p, action = p.metadata.name, exclude = null } if var.base_domain != ""],
    [for p in local.kong_validating_policy_files : { policy = p, action = p.metadata.name, exclude = null }],
    [for p in local.pool_validating_policy_files : { policy = p, action = p.metadata.name, exclude = null } if local.pool_policies_enabled],
    # 写しは常に Audit（audit_only）。可変の値は元のポリシーの名前で引く（base_name）。
    [for p in local.audit_twin_policies : { policy = p, action = p.metadata.annotations["example.io/audit-twin-of"], base_name = p.metadata.annotations["example.io/audit-twin-of"], audit_only = true, exclude = null }],
  )

  validating_policies = [
    for s in local.validating_policy_sources : merge(s.policy, {
      spec = merge(
        s.policy.spec,
        {
          validationActions = [!try(s.audit_only, false) && local.validating_policy_action[s.action] == "Enforce" ? "Deny" : "Audit"]
          # 省いても chart の webhook 既定で Fail になるが、Kyverno 停止時に素通りさせない意図を残す。
          # 写し（audit_only）は Ignore。Pod を止めない約束なので、写しの式の評価エラーで免除 namespace の
          # Pod 作成を拒否させない（元のポリシーは例外で skip されていて、写しで初めて評価される）。
          # Kyverno の停止時は、元のポリシーの Fail で拒否される（例外は Kyverno の中で評価されるため）。これは変わらない。
          failurePolicy = try(s.audit_only, false) ? "Ignore" : "Fail"
        },
        # 条件付きのキーは for-if で足す（三項演算子だと {} とオブジェクトの型が合わない）。
        {
          for k in ["autogen"] : k => { podControllers = { controllers = local.pod_controllers } }
          if contains(flatten([for r in s.policy.spec.matchConstraints.resourceRules : r.resources]), "pods")
        },
        {
          for k in ["variables"] : k => [
            for v in s.policy.spec.variables : merge(v, {
              for e in [try(local.validating_policy_variable_overrides[try(s.base_name, s.policy.metadata.name)][v.name], "")] : "expression" => e if e != ""
            })
          ] if can(s.policy.spec.variables)
        },
        {
          for k in ["matchConstraints"] : k => merge(s.policy.spec.matchConstraints, {
            namespaceSelector = {
              matchExpressions = [{
                key      = "kubernetes.io/metadata.name"
                operator = "NotIn"
                values   = s.exclude
              }]
            }
          }) if s.exclude != null
        },
      )
    })
  ]

  # module が autogen を付けたのに Kyverno の CanAutoGen が false だと、autogen は黙って外れ、
  # Deployment 等は admission で止まらず Pod 作成時にだけ止まる（以前、これで 10 本とも外しかけた）。
  # kyverno test は無改変ファイルしか見ないので、module の加工後の形をここで v1.19.1 の条件と突き合わせる。
  # 条件は v1.19.1 の pkg/cel/autogen/support.go（CanAutoGen）の写し。chart を上げる MR では上流の条件と突き合わせ直す。
  autogen_ineligible_policies = [
    for p in local.validating_policies : p.metadata.name if can(p.spec.autogen) && !(
      length(p.spec.matchConstraints.resourceRules) == 1 &&
      length(try(p.spec.matchConstraints.excludeResourceRules, [])) == 0 &&
      length(try(p.spec.matchConstraints.objectSelector.matchLabels, {})) == 0 &&
      length(try(p.spec.matchConstraints.objectSelector.matchExpressions, [])) == 0 &&
      length(try(p.spec.matchConstraints.resourceRules[0].resourceNames, [])) == 0 &&
      p.spec.matchConstraints.resourceRules[0].apiGroups == [""] &&
      p.spec.matchConstraints.resourceRules[0].apiVersions == ["v1"] &&
      p.spec.matchConstraints.resourceRules[0].resources == ["pods"]
    )
  ]

  # -ephemeral を作る行が消えても、上の precondition は何も言わない（autogen を付けないポリシーは見ない）。
  # 元の 10 本と同じ数だけ、pods/ephemeralcontainers の 1 要素だけを見る -ephemeral があることを別に確かめる。
  # 比較先は ephemeral_containers_rule を使わずリテラルで書く（ローカルを書き換えると両辺が一緒に変わって通るため）。
  pod_security_ephemeral_names = [for p in local.pod_security_policies : "${p.metadata.name}-ephemeral"]
  missing_ephemeral_policies = [
    for n in local.pod_security_ephemeral_names : n if length([
      for p in local.validating_policies : p if p.metadata.name == n && p.spec.matchConstraints.resourceRules == [{
        apiGroups = [""], apiVersions = ["v1"], operations = ["UPDATE"], resources = ["pods/ephemeralcontainers"]
      }]
    ]) != 1
  ]

  # `-ephemeral` の ValidatingPolicy は pods/ephemeralcontainers を対象にするため、Kyverno は
  # reports / background / admission コントローラにこのサブリソースの読み取り権限を要求する。
  # 無いと status の RBACPermissionsGranted が False になり、ready=false のままになる
  # （webhook 自体は登録され、拒否は動く。gcp/test の apply で実測。apply の kubectl wait が
  # 120 秒待って落ちる）。kyverno:view-httproutes と同じ aggregate の形で付与する。
  #
  # 権限はポリシーの作成・更新のときにだけ確かめられ、後から付けても再評価されない（gcp/test で実測）。
  # そのため manifest とは別に先に apply し、コントローラに集約されるまで待つ（policy_apply_script）。
  # （この一覧にはノードプール向けの pool_rbac も入るので、pool_rbac を変えても -ephemeral の annotation が変わり、10 本が in-place 更新になる。害は無い）
  # 既にある -ephemeral は spec が変わらず kubectl apply が unchanged になるので、example.io/rbac-revision
  # の annotation にこの内容の hash を持たせ、権限を変えたときにポリシーが更新されるようにする。
  kyverno_rbac_aggregate_labels = {
    "rbac.kyverno.io/aggregate-to-admission-controller"  = "true"
    "rbac.kyverno.io/aggregate-to-background-controller" = "true"
    "rbac.kyverno.io/aggregate-to-reports-controller"    = "true"
  }
  # -ephemeral の権限に、ノードプール向けの MutatingPolicy の権限（pool_rbac。4 本を作る環境だけ）を足す。名前は
  # 歴史的経緯で ephemeral_containers_rbac のまま（ポリシーより先に apply して集約を待つ、同じ仕組みに載せるため）。
  ephemeral_containers_rbac = concat([{
    apiVersion = "rbac.authorization.k8s.io/v1"
    kind       = "ClusterRole"
    metadata = {
      name   = "kyverno:view-pods-ephemeralcontainers"
      labels = local.kyverno_rbac_aggregate_labels
    }
    rules = [{
      apiGroups = [""]
      resources = ["pods/ephemeralcontainers"]
      verbs     = ["get", "list", "watch"]
    }]
  }], [for r in [local.pool_rbac] : r if local.pool_policies_enabled])
  # 集約されるのを待つ rule。コントローラの ClusterRole の rules を見る。
  #
  # リソース名だけで待たない。jobs・cronjobs・pods/ephemeralcontainers のような名前は、Kyverno の既定の集約や chart の
  # 他の rule に別の verbs で既にあるかもしれず（未確認）、あれば名前だけの待ちは 1 回目で通って、こちらの集約を待たずに
  # ポリシーを作ってしまう（kubectl で陰性対照を取った）。集約は rule をそのまま写すので、ephemeral_containers_rbac の
  # 全 rule を "apiGroups|resources|verbs" の 1 行にして、行ごと一致するまで待つ（policy_apply_script の jsonpath と
  # 同じ書式）。ephemeral_containers_rbac の rules を変えれば待つ行も変わる（書き写さない）。
  rbac_wait_rules = flatten([
    for c in local.ephemeral_containers_rbac : [
      for r in c.rules : "${join(" ", r.apiGroups)}|${join(" ", r.resources)}|${join(" ", r.verbs)}"
    ]
  ])

  kyverno_policies_manifest = {
    apiVersion = "v1"
    kind       = "List"
    items = concat([
      {
        apiVersion = "kyverno.io/v1"
        kind       = "ClusterPolicy"
        metadata = {
          name = "verify-image-signature"
          annotations = {
            "policies.kyverno.io/title"       = "コンテナイメージの署名検証"
            "policies.kyverno.io/category"    = "Supply Chain Security"
            "policies.kyverno.io/severity"    = "high"
            "policies.kyverno.io/description" = "GitLab Container Registry の Cosign 署名を検証する。keyless(Fulcio/Rekor)で scalar-labs グループの CI が署名したイメージのみ許可する。除外リスト system_namespaces が残る環境（azure/test）だけ、その namespace は対象外。"
          }
        }
        spec = {
          rules = [merge({
            name  = "verify-image-signature"
            match = { any = [{ resources = { kinds = ["Pod"] } }] }
            verifyImages = [merge({
              imageReferences = ["registry.gitlab.com/your-group/*"]
              # Enforce にすると mutateDigest = false のため missing digest で全 Pod が弾かれる。
              # 解消後に Enforce へ戻す。
              failureAction = local.failure_action["verify-image-signature/verify-image-signature"]
              # mutateDigest = true にするとイメージ参照が repo:tag@sha256:... に書き換えられ、
              # restrict-image-allowlist（文字列完全一致・Enforce）に弾かれる。解消後に有効化すること。
              mutateDigest = false
              required     = true
              attestors = [{
                entries = [{
                  keyless = {
                    issuer = "https://gitlab.com"
                    # Fulcio が証明書 SAN に入れるのは OIDC クレーム名（project_path:...）ではなく
                    # ビルド設定の URI（<server>/<project_path>//<CI設定パス>@<ref>）。
                    # 共通の CI テンプレート の verify-image ジョブの COSIGN_IDENTITY_REGEXP と同じ値にすること。
                    subjectRegExp = "^https://gitlab\\.com/scalar-labs/.+"
                    rekor         = { url = "https://rekor.sigstore.dev" }
                  }
                }]
              }]
            }, local.image_registry_credentials)]
            },
            # 除外 namespace が無い環境は exclude を付けない（空の namespaces を API に送らない）。
            local.system_namespaces_exclude != null ? {
              exclude = { any = [{ resources = { namespaces = local.sorted_system_namespaces } }] }
            } : {}
          )]
        }
      }
      # 例外はポリシーより前に置く（kubectl apply は List を先頭から作る）。ただし Kyverno が例外を
      # 読み込むのは非同期なので、同じ apply で除外リストを外すと、例外の対象が止められる窓は残る。
    ], local.pool_mutating_policies, local.httproute_policies, local.kong_plugin_policies, local.policy_exceptions, local.validating_policies)
  }

  # kubectl apply の完了は「オブジェクトが作られた」までで、admission webhook への登録は
  # Kyverno コントローラの非同期の再構成後になる。待たないと、直後に作られる HTTPRoute が
  # 注入も検証も受けない窓に入る（更地 apply では秒オーダーで後続が走る）。
  # 待ち先は適用したマニフェストから引く（列挙すると、ポリシーを足したときに黙って対象外になる）。
  #
  # ⚠️ 塞げるのは新規作成の窓だけ。既にあるポリシーを更新する apply では前の世代の
  # Ready=True / ready=true がそのまま残っているため、この wait は再構成を待たずに即座に
  # 抜ける（例: base_domain を変えて MutatingPolicy の式が変わる apply では、古い式のまま
  # 注入される窓が残る）。更新の反映まで担保したいなら observedGeneration を見る必要がある。
  # PolicyException は Ready を持たず、待つものが無いので外す。
  policy_kinds_without_ready = ["PolicyException"]
  policy_wait_names = {
    for kind in distinct([
      for i in local.kyverno_policies_manifest.items : i.kind
      if endswith(split("/", i.apiVersion)[0], "kyverno.io") && !contains(local.policy_kinds_without_ready, i.kind)
    ]) :
    kind => [for i in local.kyverno_policies_manifest.items : i.metadata.name if i.kind == kind]
  }

  # kind ごとの待ち条件。CEL 型の条件は status.conditionStatus 配下で kubectl の
  # --for=condition に当たらないため jsonpath で見る（Kyverno v1.18.2・v1.19.1 で実測）。
  # 未知の kind は null_resource の precondition で plan エラーにする。
  # 黙って待たずに進むより、ここに条件を足させる。
  policy_wait_conditions = {
    ClusterPolicy    = "condition=Ready"
    MutatingPolicy   = "jsonpath='{.status.conditionStatus.ready}'=true"
    ValidatingPolicy = "jsonpath='{.status.conditionStatus.ready}'=true"
  }

  # 対象が 0 本の kind は kubectl wait が引数不足で落ちるので行ごと出さない。
  policy_wait_commands = [
    for kind, names in local.policy_wait_names :
    join(" ", concat(
      # 未知の kind は precondition が止めるので、ここでは Invalid index にせず空で組む
      ["kubectl wait --kubeconfig \"$KUBECONFIG_PATH\" --for=${lookup(local.policy_wait_conditions, kind, "")} --timeout=120s"],
      [for n in names : "${lower(kind)}/${n}"],
    ))
  ]

  # 以前の作業で新型（ValidatingPolicy・MutatingPolicy）に置き換えた旧型。apply は prune しないので、
  # マニフェストから外すだけではクラスタに残り、新型と二重に評価され続ける（8 本は同名の ValidatingPolicy、
  # ノードプール向けの 4 本は別名の MutatingPolicy 3 本と ValidatingPolicy 1 本）。新型の wait の後に消す
  # （新型が Ready になる前に消すと、その間どちらも効かない）。
  # スクリプトは null_resource の triggers が変わる apply でだけ走る（毎回の apply ではない）。
  # 走ったときも --ignore-not-found なので、消し終えた環境と更地では何もしない。
  # 名前をここから外すのは、全環境で消えたことを確かめた後（外すと消し損ねた環境に残る）。
  # 遅くとも chart を 3.10（v1.20）に上げる MR で空にする。CRD が無いと --ignore-not-found でも落ちる。
  # 空にすると削除の行は出なくなる（下の policy_apply_script）。
  #
  # Karpenter 向けだった旧型 4 本（inject-karpenter-app-scheduling・inject-karpenter-scalar-scheduling・
  # protect-karpenter-disruption・require-resource-limits-karpenter-workloads）も、ここに足して消す。
  # 先の MRでマニフェストから外し、新型 4 本（MutatingPolicy 3 本・ValidatingPolicy 1 本）が
  # staging・gcp/test で Ready になり、namespace のラベルと Pod の nodeSelector / toleration が入ったことを
  # 確かめてから足した。新型が Ready になった後の wait の後に消すので、消えてから新型が効くまでの隙間は無い。
  retired_cluster_policies = [
    "disallow-host-namespaces",
    "disallow-privileged-containers",
    "require-httproute-auth-plugin",
    "require-httproute-ip-restriction",
    "require-labels",
    "restrict-httproute-hostname",
    "restrict-image-allowlist",
    "restrict-service-type",
    "inject-karpenter-app-scheduling",
    "inject-karpenter-scalar-scheduling",
    "protect-karpenter-disruption",
    "require-resource-limits-karpenter-workloads",
  ]

  # 可変の値（ポリシー JSON・kubeconfig のパス）は environment で渡し、スクリプトに埋め込まない。
  # シェルのヒアドキュメントで JSON を渡していたときは、<<-EOT にテンプレート指令を足しただけで
  # 行頭の空白が残って終端が認識されず、apply も wait も実行されないまま exit 0 で終わった。
  policy_apply_script = join("\n", concat([
    "set -eu",
    ": \"$${KYVERNO_POLICIES:?}\" \"$${KYVERNO_RBAC:?}\" \"$${KUBECONFIG_PATH:?}\"",
    # -ephemeral とノードプール向けの権限（ephemeral_containers_rbac）はポリシーより先に入れ、3 つのコントローラの ClusterRole に集約されるのを待つ。
    # 集約は非同期で、反映前にポリシーを作ると RBACPermissionsGranted=False のまま固まる。
    "echo 'kyverno: pods/ephemeralcontainers とノードプール向け（pods・jobs・cronjobs）の読み取り権限を先に入れる'",
    "printf '%s' \"$KYVERNO_RBAC\" | kubectl apply --kubeconfig \"$KUBECONFIG_PATH\" -f -",
    # 集約先の ClusterRole（chart が kyverno:<admission|background|reports>-controller の名前で作る。gcp/test の v1.19.1 で実測）の
    # rules を直接見る。--as で SA になりすます形だと、apply の主体に impersonate の権限が要る。
    # rule を行ごと照合する（rbac_wait_rules のコメント。名前だけだと別の rule の同名で素通りする）。
    "for rule in ${join(" ", [for l in local.rbac_wait_rules : "'${l}'"])}; do for r in admission background reports; do n=0; until kubectl get clusterrole \"kyverno:$r-controller\" --kubeconfig \"$KUBECONFIG_PATH\" -o jsonpath='{range .rules[*]}{.apiGroups[*]}|{.resources[*]}|{.verbs[*]}{\"\\n\"}{end}' | grep -qxF \"$rule\"; do n=$((n + 1)); [ \"$n\" -lt 30 ] || { echo \"kyverno: ClusterRole kyverno:$r-controller に rule「$rule」が集約されない\" >&2; exit 1; }; sleep 2; done; done; done",
    # 同じ束をまず --dry-run=server で通す。kubectl apply は webhook に拒否されたものだけを作らず、
    # 残りは作ったうえで非 0 で終わる（: 例外 3 件が入って 4 件が拒否され、set -e で後ろの wait と
    # 削除が飛んだ）。dry-run は admission webhook まで通るので、全部受け付けられるときだけ本番に進む。
    # policyRefs の参照先の有無は webhook が見ないので、同じ束で足すポリシーと例外も dry-run で落ちない。
    # 例外とポリシーを検査する webhook の設定は、chart ではなく Kyverno のコントローラが起動後に作る
    # （v1.19.1 cmd/kyverno/main.go の genericwebhookcontroller）。Kyverno を初めて入れる apply で
    # 登録前に dry-run が走ると、何も検査されずに通ってしまうので、2 つの設定ができるまで待つ。
    # 名前は gcp/test・aws/test の v1.19.1 で実測。chart を上げたら名前が変わっていないか見る
    # （変わると 300 秒待って落ちる側）。kubectl wait --for=create は kubectl 1.31 以降。
    "echo 'kyverno: 例外とポリシーの webhook の登録を待つ'",
    "kubectl wait --kubeconfig \"$KUBECONFIG_PATH\" --for=create --timeout=300s validatingwebhookconfiguration/kyverno-cel-exception-validating-webhook-cfg validatingwebhookconfiguration/kyverno-policy-validating-webhook-cfg",
    "echo 'kyverno: --dry-run=server で確かめる（拒否されたら本番の apply に進まない）'",
    "printf '%s' \"$KYVERNO_POLICIES\" | kubectl apply --kubeconfig \"$KUBECONFIG_PATH\" --dry-run=server -f -",
    "echo 'kyverno: 本番の apply'",
    "printf '%s' \"$KYVERNO_POLICIES\" | kubectl apply --kubeconfig \"$KUBECONFIG_PATH\" -f -",
    ], local.policy_wait_commands,
    # 空のまま渡すと kubectl delete が「no name was specified」で落ちる（--ignore-not-found でも）ので行ごと出さない。
    length(local.retired_cluster_policies) == 0 ? [] : [
      "kubectl delete --kubeconfig \"$KUBECONFIG_PATH\" --ignore-not-found clusterpolicy ${join(" ", local.retired_cluster_policies)}",
    ],
    # 写しを消すのも外す向き（Audit の評価が減るだけ）なので wait の後でよい。候補が 0 本の行は出さない（kubectl delete が名前なしで落ちるため）。
    length(local.audit_twins_to_delete) == 0 ? [] : [
      "kubectl delete --kubeconfig \"$KUBECONFIG_PATH\" --ignore-not-found validatingpolicy.policies.kyverno.io ${join(" ", local.audit_twins_to_delete)}",
    ],
    # 例外を消すのは外す向き（ポリシーが効く側）なので、新型の wait の後でよい。
    # CRD が無いと --ignore-not-found でも落ちる。CRD が無ければ例外も無いので飛ばす
    # （get の失敗は set -e で落とす。--ignore-not-found で空になるのは CRD が無いときだけ）。
    length(local.policy_exceptions_to_delete) == 0 ? [] : [
      "policy_exception_crd=$(kubectl get crd --kubeconfig \"$KUBECONFIG_PATH\" --ignore-not-found -o name policyexceptions.policies.kyverno.io)",
      "[ -z \"$policy_exception_crd\" ] || kubectl delete --kubeconfig \"$KUBECONFIG_PATH\" --ignore-not-found -n ${local.namespace} policyexception.policies.kyverno.io ${join(" ", local.policy_exceptions_to_delete)}",
  ]))
}

# ============================================================
# ClusterPolicy の適用（null_resource + kubectl apply）
#
# kubernetes_manifest は plan 時に CRD の存在を検証し、Kyverno 未インストール状態だと
# plan エラーになるため使えない（ESO の CRD bundle 適用と同じ回避策）。
# 各ポリシーの内容は annotations の title/description を参照。
#
# 【注意】spec.validationFailureAction は意図的に未指定。過去（d45c1efd, ）
#   rule-level の failureAction だけでは spec-level の Audit 補完が優先されenforcement
#   が効かない事故があり（kyverno/kyverno#11849 の既知バグに一致）一時的に重複させて
#   いたが、検証（v1.14.4/v1.18.2のソースコード・minikube・staging実機）
#   で rule-level が優先されると確認できたため削除した（経緯は values.yaml も参照）。
#
# 除外 Namespace のリスト（system_namespaces / privileged_namespaces）で廃止した。
# aws/test・aws/staging・gcp/test は空で、例外は policies/exceptions/ の PolicyException で入れる。
# 例外が効くのは、対象の namespace が除外リストに無い場合だけ（リストにあるとポリシーの対象外のため）。
# azure/test だけは pod_labels も例外も入れておらず、リストを残している（Azure の再開時に、Azure の設計・実装の issue で整理する。起票は再開時）。
# 新しいインフラ系チャートはモジュールの pod_labels で app/team/env を付け、リストには足さない。
#
# 例外は、policy_exceptions から外せば apply で消える。ファイルごと消すなら retired_policy_exceptions に足す。
# ポリシーの廃止時は手動で `kubectl delete clusterpolicy <name>`（ValidatingPolicy は validatingpolicy）を実行するか、
# 旧型なら retired_cluster_policies に足して apply で消す
# （Kyverno 自体を Helm でアンインストールする場合は CRD ごと削除されるため不要）。
# base_domain を "" に戻して HTTPRoute ポリシーを生成対象から外す場合も同様に残存する。
# ============================================================

resource "null_resource" "kyverno_policies" {
  count = var.enabled ? 1 : 0

  lifecycle {
    # キー名を間違えても try() が既定値に落ちるだけなので、
    # Audit にしたつもりで Enforce のまま動く（黙った無効化）。plan で止める。
    precondition {
      condition     = length(setsubtract(keys(var.policy_failure_actions), local.valid_failure_action_keys)) == 0
      error_message = "policy_failure_actions に未知のキーが含まれている: ${join(", ", setsubtract(keys(var.policy_failure_actions), local.valid_failure_action_keys))}。指定できるのは ${join(", ", sort(local.valid_failure_action_keys))}。<名前>-ephemeral は元の名前の値を継ぐので、元の名前で指定すること。"
    }
    precondition {
      condition     = length(local.autogen_ineligible_policies) == 0
      error_message = "autogen を付けた ValidatingPolicy が Kyverno の autogen の条件（resourceRules が pods の 1 要素だけ、excludeResourceRules・objectSelector・resourceNames なし）を満たさず、Deployment 等に効かない: ${join(", ", local.autogen_ineligible_policies)}。サブリソースなどを足すなら別のポリシーにすること。条件は Kyverno v1.19.1 の CanAutoGen の写しなので、chart を上げた後に落ちたら上流の条件も見ること。"
    }
    precondition {
      condition     = length(local.missing_ephemeral_policies) == 0
      error_message = "pods/ephemeralcontainers だけを見る -ephemeral の ValidatingPolicy が無いか形が違う: ${join(", ", local.missing_ephemeral_policies)}。kubectl debug の ephemeral container に Pod Security が当たらなくなる。"
    }
    precondition {
      condition     = length(local.missing_variable_overrides) == 0
      error_message = "ポリシーのファイルに、module が値を置き換える変数が無い: ${join(", ", local.missing_variable_overrides)}。ファイルの spec.variables か validating_policy_variable_overrides を直すこと。"
    }
    precondition {
      condition     = length(setsubtract(keys(local.policy_wait_names), keys(local.policy_wait_conditions))) == 0
      error_message = "policy_wait_conditions に待ち条件の無い kind がある: ${join(", ", sort(setsubtract(keys(local.policy_wait_names), keys(local.policy_wait_conditions))))}。待ち条件を足すか、Ready を持たない kind なら policy_kinds_without_ready に足すこと。"
    }
    precondition {
      # 綴りを間違えると、その例外は入らずに黙って何も外さない。
      condition     = length(local.unknown_policy_exception_names) == 0
      error_message = "policy_exceptions に policies/exceptions/ に無い名前がある: ${join(", ", sort(local.unknown_policy_exception_names))}。指定できるのは ${join(", ", sort(keys(local.policy_exception_files)))}。"
    }
    precondition {
      condition     = length(local.misnamed_policy_exception_files) == 0
      error_message = "policies/exceptions/ のファイル名と metadata.name が違う: ${join(", ", sort(local.misnamed_policy_exception_files))}。"
    }
    precondition {
      # 別の namespace に置くと chart の policyExceptions.namespace で無視され、黙って何も外さない。
      condition     = length(local.misplaced_policy_exceptions) == 0
      error_message = "policies/exceptions/ の PolicyException の metadata.namespace が ${local.namespace} でない: ${join(", ", local.misplaced_policy_exceptions)}。"
    }
    precondition {
      # node_provisioner が null のときは空の annotation を置いている（locals の disruption_protection）。
      # 4 本の生成条件（node_provisioner != null）と annotation の有無がずれると、protect-batch-from-disruption が
      # 空の annotation で生成され、守っているつもりのまま何も付かない。plan で止める。
      condition     = length(local.pool_mutating_policies) == 0 || (length(local.disruption_protection_annotation) == 1 && local.disruption_protection_key != "")
      error_message = "ノードプール向けのポリシーを生成するのに、退避を抑止する annotation が 1 つに決まらない。node_provisioner を karpenter または cluster-autoscaler にすること。"
    }
    precondition {
      # ラベルのキーと値は module・Argo CD・ファイル・tests に散らばる。ファイル側がずれると、検査だけが別の
      # namespace を見て、注入と検査の対象が食い違う（黙って片方だけ効く）。
      condition = alltrue([
        for p in local.pool_validating_policy_files :
        try(p.spec.matchConstraints.namespaceSelector.matchExpressions, []) == [{
          key = local.node_pool_label_key, operator = "In", values = local.node_pools
        }]
      ])
      error_message = "policies/pool-workloads/ のポリシーの namespaceSelector が、注入側と同じラベル（${local.node_pool_label_key} In ${jsonencode(local.node_pools)}）になっていない。"
    }
    precondition {
      condition     = length(local.audit_exception_problems) == 0
      error_message = "audit_exceptions の指定が写し（<名前>-exempt-audit）にできない: ${join(" / ", local.audit_exception_problems)}。免除されたまま何も見えなくなる。"
    }
    precondition {
      condition     = length(local.unknown_policy_exception_refs) == 0
      error_message = "PolicyException の policyRefs に、policies/ の ValidatingPolicy に無い名前か ValidatingPolicy 以外の kind がある: ${join(", ", local.unknown_policy_exception_refs)}。旧型 ClusterPolicy には新型の例外は効かない。module が作る <名前>-ephemeral には例外を当てない（ephemeral container は例外で通さない）。"
    }
    precondition {
      # 綴りを間違えると contains() が外れて Audit に落ちるだけなので、plan で止める。
      condition     = length(setsubtract(local.validating_policies_enforced_by_default, keys(local.validating_policy_action_defaults))) == 0
      error_message = "validating_policies_enforced_by_default に ValidatingPolicy に無い名前がある: ${join(", ", setsubtract(local.validating_policies_enforced_by_default, keys(local.validating_policy_action_defaults)))}。"
    }
    precondition {
      # 同じ名前の ClusterPolicy を足すと、スクリプトが走るたびに作った直後に消される。
      condition     = length(setintersection(local.retired_cluster_policies, lookup(local.policy_wait_names, "ClusterPolicy", []))) == 0
      error_message = "retired_cluster_policies にある名前の ClusterPolicy を適用しようとしている: ${join(", ", setintersection(local.retired_cluster_policies, lookup(local.policy_wait_names, "ClusterPolicy", [])))}。名前を変えるか、retired_cluster_policies から外すこと。"
    }
    precondition {
      condition     = length(local.policy_exceptions_without_issue) == 0
      error_message = "policies/exceptions/ の PolicyException に annotation example.io/issue が無い: ${join(", ", sort(local.policy_exceptions_without_issue))}。例外を足した根拠（文書や issue など）を書くこと。"
    }
    precondition {
      # 同じ名前のファイルがあると、選んだ環境では作った直後に消される。
      condition     = length(setintersection(local.retired_policy_exceptions, keys(local.policy_exception_files))) == 0
      error_message = "retired_policy_exceptions にある名前のファイルが policies/exceptions/ にある: ${join(", ", setintersection(local.retired_policy_exceptions, keys(local.policy_exception_files)))}。名前を変えるか、retired_policy_exceptions から外すこと。"
    }
    precondition {
      # chart 3.10.0 = アプリ v1.20.0 で ClusterPolicy が削除される（kyverno.io 実測、2026-11予定）。
      # 旧型 8 本と、ノードプール向けの旧型 4 本は消した。verify-image-signature も ClusterPolicy
      # なので、それが済むまでは上げない。
      # 桁数に依存する正規表現（^3\.(1[0-9]|[2-9][0-9])\.）だと 3.100.0 のような3桁minorで素通りするため、
      # split + tonumber で数値として比較する。
      condition = (
        tonumber(split(".", var.chart_version)[0]) < 3 ||
        (tonumber(split(".", var.chart_version)[0]) == 3 && tonumber(split(".", var.chart_version)[1]) < 10)
      )
      error_message = "Kyverno chart ${var.chart_version} は ClusterPolicy を削除した版（v1.20 以降）の可能性がある。verify-image-signature の書き換えが済むまで 3.9.x 以前に留めること。上げる MR では retired_cluster_policies も空にする（CRD が無いと kubectl delete が落ちる）。"
    }
  }

  triggers = {
    allowed_images_hash = sha256(join(",", sort(var.allowed_images)))
    chart_version       = var.chart_version
    # main.tf のコメント変更等で再実行されないよう、適用するポリシー JSON とスクリプトだけを
    # ハッシュする。kubeconfig のパスは環境によって毎回 (known after apply) なので含めない。
    dynamic_policy_hash = sha256(jsonencode(local.kyverno_policies_manifest))
    rbac_hash           = sha256(jsonencode(local.ephemeral_containers_rbac))
    apply_script_hash   = sha256(local.policy_apply_script)
  }

  provisioner "local-exec" {
    command = local.policy_apply_script
    environment = {
      KYVERNO_POLICIES = jsonencode(local.kyverno_policies_manifest)
      KYVERNO_RBAC     = jsonencode({ apiVersion = "v1", kind = "List", items = local.ephemeral_containers_rbac })
      KUBECONFIG_PATH  = var.kubeconfig_path
    }
  }

  # Kyverno の CRD（ClusterPolicy）は Helm install 後に初めて使用可能になる
  depends_on = [helm_release.this]
}
