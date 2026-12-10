# audit_exceptions: 例外が免除している範囲に、例外が効かない Audit 専用の写しを作ることを固定する。
# terraform_module_test が CI で回す。手元では terraform test -test-directory=tests でも回せる。

mock_provider "kubernetes" {}
mock_provider "helm" {}
mock_provider "null" {}

variables {
  allowed_images  = ["registry.example/app:1"]
  kubeconfig_path = "/dev/null"
  chart_version   = "3.9.1"
  base_domain     = "example.com"
}

# 既定（空）は写しを作らない
run "default_creates_no_twin" {
  command = plan

  assert {
    condition     = length(local.audit_twin_policies) == 0 && length([for p in local.validating_policies : p if endswith(p.metadata.name, "-exempt-audit")]) == 0
    error_message = "audit_exceptions が空なのに -exempt-audit が作られている"
  }

  # 作っていないので、候補の 13 本すべてを apply の最後で消す（外した写しがクラスタに残らない）
  assert {
    condition     = length(local.audit_twins_to_delete) == 13 && alltrue([for n in local.audit_twins_to_delete : endswith(n, "-exempt-audit")])
    error_message = "audit_exceptions が空なのに、消す対象の写しが 13 本ではない"
  }

  assert {
    condition     = length([for l in split("\n", local.policy_apply_script) : l if strcontains(l, "kubectl delete") && strcontains(l, "validatingpolicy.policies.kyverno.io") && strcontains(l, "disallow-host-path-exempt-audit")]) == 1
    error_message = "写しを消す kubectl delete が apply のスクリプトに入っていない"
  }
}

run "twins_follow_the_exception" {
  command = plan

  variables {
    policy_exceptions = ["eks-managed-namespaces"]
    audit_exceptions  = ["eks-managed-namespaces"]
    policy_failure_actions = {
      disallow-privileged-containers = "Enforce"
      restrict-image-allowlist       = "Enforce"
    }
  }

  # 例外の policyRefs（13 本）と同じ数だけ作る。例外のファイルが 13 本から変わったら、ここも見直す。
  assert {
    condition     = length(local.audit_twin_policies) == 13 && length(local.audit_twin_policies) == length(local.policy_exception_files["eks-managed-namespaces"].spec.policyRefs)
    error_message = "写しの数が、例外の policyRefs の数（13）と合わない"
  }

  # 作っている写しは消さない
  assert {
    condition     = length(local.audit_twins_to_delete) == 0 && length(local.audit_twin_candidate_names) == 13
    error_message = "作っている写しが消す対象に入っている（apply のたびに作っては消す）"
  }

  assert {
    condition     = length([for l in split("\n", local.policy_apply_script) : l if strcontains(l, "kubectl delete") && strcontains(l, "disallow-host-path-exempt-audit")]) == 0
    error_message = "作っている写しを消す kubectl delete が apply のスクリプトに入っている"
  }

  # 例外の policyRefs に、写しの名前が入っていない（入っていると例外が写しにも効いて、何も見えなくなる）
  assert {
    condition     = length([for r in local.policy_exception_files["eks-managed-namespaces"].spec.policyRefs : r.name if endswith(r.name, "-exempt-audit")]) == 0
    error_message = "例外の policyRefs が写し（-exempt-audit）を指している"
  }

  # 写しは常に Audit。元が Enforce（Deny）でも写しは止めない
  assert {
    condition = alltrue([
      for p in local.validating_policies : p.spec.validationActions == ["Audit"] if endswith(p.metadata.name, "-exempt-audit")
    ]) && length([for p in local.validating_policies : p if endswith(p.metadata.name, "-exempt-audit")]) == 13
    error_message = "-exempt-audit の validationActions が Audit だけになっていない、または 13 本ではない"
  }

  # 写しは failurePolicy: Ignore（評価エラーや Kyverno の停止で Pod を止めない）。元のポリシーは Fail のまま
  assert {
    condition = alltrue([
      for p in local.validating_policies : p.spec.failurePolicy == (endswith(p.metadata.name, "-exempt-audit") ? "Ignore" : "Fail")
    ])
    error_message = "-exempt-audit の failurePolicy が Ignore でない、または元のポリシーの failurePolicy が Fail でない"
  }

  # 元のポリシーは変わらない（Enforce にした 2 本は Deny のまま）
  assert {
    condition = length([
      for p in local.validating_policies : p.metadata.name
      if contains(["disallow-privileged-containers", "restrict-image-allowlist"], p.metadata.name) && p.spec.validationActions == ["Deny"]
    ]) == 2
    error_message = "元のポリシーの Deny が写しの追加で変わった"
  }

  # 写しの対象は例外が免除している namespace だけ（In）。元のポリシーの namespaceSelector は付けない（除外リストが空）
  assert {
    condition = alltrue([
      for p in local.validating_policies :
      jsonencode(p.spec.matchConstraints.namespaceSelector.matchExpressions) == jsonencode([{
        key    = "kubernetes.io/metadata.name", operator = "In",
        values = ["amazon-guardduty", "kube-node-lease", "kube-public", "kube-system"]
      }]) if endswith(p.metadata.name, "-exempt-audit")
    ])
    error_message = "-exempt-audit の namespaceSelector が、例外の matchConditions の namespace（amazon-guardduty・kube-node-lease・kube-public・kube-system）の In になっていない"
  }

  # 写しにも環境の値が入る。restrict-image-allowlist の許可リストがテスト用の値のままだと、全 Pod が fail に見える
  assert {
    condition = length([
      for p in local.validating_policies : p
      if p.metadata.name == "restrict-image-allowlist-exempt-audit"
      && length([for v in p.spec.variables : v if v.name == "allowedImages" && v.expression == jsonencode(["registry.example/app:1"])]) == 1
    ]) == 1
    error_message = "restrict-image-allowlist-exempt-audit の allowedImages が環境の値に置き換わっていない"
  }

  # Pod を見る写しには autogen が付く（Deployment 等にも効く）
  assert {
    condition = alltrue([
      for p in local.validating_policies : can(p.spec.autogen) if p.metadata.name == "disallow-host-path-exempt-audit"
    ]) && length([for p in local.validating_policies : p if p.metadata.name == "disallow-host-path-exempt-audit"]) == 1
    error_message = "disallow-host-path-exempt-audit に autogen が付いていない"
  }
}

run "gke_exception_namespaces" {
  command = plan

  variables {
    policy_exceptions = ["gke-managed-namespaces"]
    audit_exceptions  = ["gke-managed-namespaces"]
  }

  assert {
    condition     = contains(local.audit_twin_namespaces["disallow-host-path"], "gmp-system") && contains(local.audit_twin_namespaces["disallow-host-path"], "gke-managed-networking-dra-driver") && contains(local.audit_twin_namespaces["disallow-host-path"], "kube-system")
    error_message = "GKE の例外の namespace（gmp-system など）が写しの対象に入っていない"
  }
}

# 陰性対照: policy_exceptions に入れていない例外は、写しにできない
run "audit_exception_must_be_installed" {
  command = plan

  variables {
    policy_exceptions = []
    audit_exceptions  = ["eks-managed-namespaces"]
  }

  expect_failures = [null_resource.kyverno_policies]
}

# 陰性対照: 存在しない例外
run "audit_exception_must_exist" {
  command = plan

  variables {
    policy_exceptions = ["eks-managed-namespaces"]
    audit_exceptions  = ["no-such-exception"]
  }

  expect_failures = [null_resource.kyverno_policies]
}

# 陰性対照: namespace を式で持たない例外（falco はラベルで絞る）は、写しの範囲が決まらないので止める
run "audit_exception_needs_namespaces" {
  command = plan

  variables {
    policy_exceptions = ["falco"]
    audit_exceptions  = ["falco"]
  }

  expect_failures = [null_resource.kyverno_policies]
}

# 陰性対照（除外リスト）: 範囲の namespace が除外リストと重なると、元のポリシーが見ない namespace まで写しが評価するので止める
run "audit_exception_must_not_overlap_exclude_list" {
  command = plan

  variables {
    policy_exceptions     = ["eks-managed-namespaces"]
    audit_exceptions      = ["eks-managed-namespaces"]
    system_namespaces     = ["kube-system"]
    privileged_namespaces = []
  }

  expect_failures = [null_resource.kyverno_policies]
}

# 重ならなければ通る（上の陰性対照が、除外リストを渡しただけで常に落ちているのではないことの確認）
run "audit_exception_with_disjoint_exclude_list" {
  command = plan

  variables {
    policy_exceptions     = ["eks-managed-namespaces"]
    audit_exceptions      = ["eks-managed-namespaces"]
    system_namespaces     = ["monitoring"]
    privileged_namespaces = ["falco"]
  }

  assert {
    condition     = length(local.audit_exception_problems) == 0 && length(local.audit_twin_policies) == 13
    error_message = "除外リストと重ならないのに、写しが作られない / problems が出ている"
  }
}
