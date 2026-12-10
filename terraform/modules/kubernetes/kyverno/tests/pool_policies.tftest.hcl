# ノードプール向けの 4 本の生成条件・対象の選び方・annotation を固定する。
# terraform_module_test が CI で回す。手元では terraform test -test-directory=tests でも回せる。

mock_provider "kubernetes" {}
mock_provider "helm" {}
mock_provider "null" {}

variables {
  allowed_images  = []
  kubeconfig_path = "/dev/null"
  chart_version   = "3.9.1"
  base_domain     = "example.com"
}

run "null_provisioner_creates_none" {
  command = plan

  assert {
    condition     = length(local.pool_mutating_policies) == 0
    error_message = "node_provisioner が null なのに MutatingPolicy を作っている"
  }

  assert {
    condition     = length([for p in local.validating_policies : p if p.metadata.name == "require-resource-limits-pool-workloads"]) == 0
    error_message = "node_provisioner が null なのに require-resource-limits-pool-workloads を作っている"
  }

  assert {
    condition     = length([for r in local.ephemeral_containers_rbac : r if r.metadata.name == "kyverno:view-pool-workloads"]) == 0 && !contains(local.rbac_wait_rules, "batch|jobs cronjobs|get list watch")
    error_message = "node_provisioner が null なのにノードプール向けの権限を先行 apply している"
  }

  # キーの一覧は環境で変えない（tfvars の policy_failure_actions のキーが環境で黙って無効にならないように）。
  assert {
    condition     = contains(keys(local.validating_policy_action_defaults), "require-resource-limits-pool-workloads")
    error_message = "action の既定値のキーに require-resource-limits-pool-workloads が無い"
  }
}

run "karpenter_creates_four_selected_by_label" {
  command = plan

  variables {
    node_provisioner = "karpenter"
  }

  assert {
    condition     = toset([for p in local.pool_mutating_policies : p.metadata.name]) == toset(["inject-app-pool-scheduling", "inject-scalar-pool-scheduling", "protect-batch-from-disruption"]) && length(local.pool_mutating_policies) == 3
    error_message = "MutatingPolicy が 3 本（inject-app-pool-scheduling / inject-scalar-pool-scheduling / protect-batch-from-disruption）になっていない"
  }

  assert {
    condition     = alltrue([for p in local.pool_mutating_policies : p.kind == "MutatingPolicy" && p.apiVersion == "policies.kyverno.io/v1"])
    error_message = "ノードプール向けの mutate が MutatingPolicy（policies.kyverno.io/v1）になっていない"
  }

  assert {
    condition     = length([for p in local.kyverno_policies_manifest.items : p if p.kind == "ClusterPolicy" && can(regex("karpenter|pool", p.metadata.name))]) == 0
    error_message = "ノードプール向けの ClusterPolicy をマニフェストに入れている（旧型は作らない）"
  }

  # MutatingPolicy が要る読み取り権限（pods・jobs・cronjobs）は、ポリシーと同じ List ではなく、先に apply して集約を待つ
  # ephemeral_containers_rbac に入れる。同じ List に入れると、集約前にポリシーが作られて ready=false で固まる。
  assert {
    condition = (
      length([for r in local.ephemeral_containers_rbac : r if r.metadata.name == "kyverno:view-pool-workloads"]) == 1
      && length([for i in local.kyverno_policies_manifest.items : i if i.kind == "ClusterRole" && i.metadata.name == "kyverno:view-pool-workloads"]) == 0
      && contains(local.rbac_wait_rules, "batch|jobs cronjobs|get list watch")
      && contains(local.rbac_wait_rules, "|pods/ephemeralcontainers|get list watch")
    )
    error_message = "kyverno:view-pool-workloads が先行 apply（ephemeral_containers_rbac）に入っていない、または集約の待ちが rule の行（batch|jobs cronjobs|get list watch と |pods/ephemeralcontainers|get list watch）になっていない"
  }

  # 注入は app / scalar それぞれのラベルの値だけに当たる。
  assert {
    condition = alltrue([
      for p in local.pool_mutating_policies : p.spec.matchConstraints.namespaceSelector.matchLabels["example.io/node-pool"] == trimsuffix(trimprefix(p.metadata.name, "inject-"), "-pool-scheduling")
      if startswith(p.metadata.name, "inject-")
    ])
    error_message = "inject-<pool>-pool-scheduling の namespaceSelector が example.io/node-pool=<pool> になっていない"
  }

  assert {
    condition     = length(local.pool_validating_policy_files) == 1 && length([for p in local.validating_policies : p if p.metadata.name == "require-resource-limits-pool-workloads"]) == 1
    error_message = "require-resource-limits-pool-workloads が 1 本作られていない"
  }

  # 対象はファイルの namespaceSelector（ラベル）。除外リストの NotIn を足さない。
  assert {
    condition = alltrue([
      for p in local.validating_policies : p.spec.matchConstraints.namespaceSelector.matchExpressions[0].key == "example.io/node-pool"
      if p.metadata.name == "require-resource-limits-pool-workloads"
    ])
    error_message = "require-resource-limits-pool-workloads の namespaceSelector がラベルの選択になっていない"
  }

  # Deployment 等にも効かせる（Pod 作成時だけでなく apply 時に止める）。
  assert {
    condition = alltrue([
      for p in local.validating_policies : can(p.spec.autogen.podControllers)
      if p.metadata.name == "require-resource-limits-pool-workloads"
    ])
    error_message = "require-resource-limits-pool-workloads に autogen が付いていない"
  }

  # 旧型で Enforce だったものを緩めない。
  assert {
    condition = alltrue([
      for p in local.validating_policies : p.spec.validationActions == ["Deny"]
      if p.metadata.name == "require-resource-limits-pool-workloads"
    ])
    error_message = "require-resource-limits-pool-workloads の既定が Enforce（Deny）になっていない"
  }

  assert {
    condition = alltrue([
      for p in local.pool_mutating_policies : strcontains(p.spec.mutations[0].jsonPatch.expression, "karpenter.sh~1do-not-disrupt")
      if p.metadata.name == "protect-batch-from-disruption"
    ])
    error_message = "karpenter の annotation（/ を ~1 に直したキー）が protect-batch-from-disruption の JSONPatch に入っていない"
  }
}

run "cluster_autoscaler_uses_safe_to_evict" {
  command = plan

  variables {
    node_provisioner = "cluster-autoscaler"
  }

  assert {
    condition = alltrue([
      for p in local.pool_mutating_policies : (
        strcontains(p.spec.mutations[0].jsonPatch.expression, "cluster-autoscaler.kubernetes.io~1safe-to-evict")
        && strcontains(p.spec.mutations[0].jsonPatch.expression, "'false'")
        && !strcontains(p.spec.mutations[0].jsonPatch.expression, "karpenter")
      ) if p.metadata.name == "protect-batch-from-disruption"
    ])
    error_message = "cluster-autoscaler の annotation（safe-to-evict=false）になっていない"
  }
}

run "unknown_provisioner_is_rejected" {
  command = plan

  variables {
    node_provisioner = "nodeadm"
  }

  expect_failures = [var.node_provisioner]
}

# Karpenter 向けだった旧 ClusterPolicy 4 本は retired_cluster_policies に入れて apply で消す。
# 新型と同時に消すと、消えてから新型が効くまでの隙間ができるので、削除は新型の wait の後に置く。
run "old_karpenter_cluster_policies_are_retired_after_new_ones_are_ready" {
  command = plan

  variables {
    node_provisioner = "karpenter"
  }

  assert {
    condition = alltrue([
      for n in ["inject-karpenter-app-scheduling", "inject-karpenter-scalar-scheduling", "protect-karpenter-disruption", "require-resource-limits-karpenter-workloads"] :
      contains(local.retired_cluster_policies, n) && anytrue([for l in split("\n", local.policy_apply_script) : startswith(l, "kubectl delete ") && contains(split(" ", l), n)])
    ])
    error_message = "旧 4 本（inject-karpenter-*・protect-karpenter-disruption・require-resource-limits-karpenter-workloads）が retired_cluster_policies か削除の行に無い"
  }

  # 順序は行番号で見る。wait は kind ごとに別の行（ClusterPolicy・MutatingPolicy・ValidatingPolicy）で出るので、
  # 「wait が 1 行ある」だけだと、削除を最初の kind の wait の直後に動かしても通る。
  # 削除の行が 1 本で、本番の apply の行より後、かつ --timeout=120s の wait の全行（policy_wait_commands と同数）より後にあること。
  assert {
    condition = (
      length([for i, l in split("\n", local.policy_apply_script) : i if startswith(l, "kubectl delete ") && strcontains(l, " clusterpolicy ")]) == 1 &&
      length([for i, l in split("\n", local.policy_apply_script) : i if startswith(l, "kubectl wait ") && strcontains(l, "--timeout=120s")]) == length(local.policy_wait_commands) &&
      length([for i, l in split("\n", local.policy_apply_script) : i if l == "echo 'kyverno: 本番の apply'"]) == 1 &&
      alltrue([
        for d in [for i, l in split("\n", local.policy_apply_script) : i if startswith(l, "kubectl delete ") && strcontains(l, " clusterpolicy ")] : alltrue(concat(
          [for w in [for i, l in split("\n", local.policy_apply_script) : i if startswith(l, "kubectl wait ") && strcontains(l, "--timeout=120s")] : d > w],
          [for a in [for i, l in split("\n", local.policy_apply_script) : i if l == "echo 'kyverno: 本番の apply'"] : d > a],
        ))
      ])
    )
    error_message = "旧型の削除の行が 1 本でないか、本番の apply と新型の wait（kind ごとの全行）より後に無い"
  }

  # 上の順序の検査は、wait の行が全部あることと、削除がその全部より後にあることを見る。wait の行の中身までは見ない。
  # verify-image-signature（ClusterPolicy）の wait だけが残り、新型の kind が wait から外れても行数が合うことがあるので、
  # 新型 4 本が wait に入っていることを名前で見る（kind は小文字で出る）。
  # 前方一致だと <名前>-ephemeral でも通るので、wait の行を空白で区切った 1 語ずつと完全一致で照合する。
  assert {
    condition = alltrue([
      for r in [
        "mutatingpolicy/inject-app-pool-scheduling",
        "mutatingpolicy/inject-scalar-pool-scheduling",
        "mutatingpolicy/protect-batch-from-disruption",
        "validatingpolicy/require-resource-limits-pool-workloads",
      ] : anytrue([for c in local.policy_wait_commands : contains(split(" ", c), r)])
    ])
    error_message = "新型 4 本（inject-app-pool-scheduling・inject-scalar-pool-scheduling・protect-batch-from-disruption・require-resource-limits-pool-workloads）のどれかが kubectl wait に入っておらず、旧型の削除が新型の Ready を待たない"
  }
}

# 旧 8 本も同じ。同名の新型（ValidatingPolicy）の wait が消えても、削除だけが残ると、新型が Ready になる前に旧型が消える。
run "old_652_cluster_policies_are_retired_after_same_name_new_ones_are_ready" {
  command = plan

  variables {
    node_provisioner = "karpenter"
  }

  assert {
    condition = alltrue([
      for n in ["disallow-host-namespaces", "disallow-privileged-containers", "require-httproute-auth-plugin", "require-httproute-ip-restriction", "require-labels", "restrict-httproute-hostname", "restrict-image-allowlist", "restrict-service-type"] :
      contains(local.retired_cluster_policies, n) && anytrue([for l in split("\n", local.policy_apply_script) : startswith(l, "kubectl delete ") && contains(split(" ", l), n)]) && anytrue([for c in local.policy_wait_commands : contains(split(" ", c), "validatingpolicy/${n}")])
    ])
    error_message = " の旧 8 本が retired_cluster_policies か削除の行に無いか、同名の新型（ValidatingPolicy）が kubectl wait に入っていない"
  }
}
