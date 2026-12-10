# 除外リスト（system_namespaces / privileged_namespaces）が空なら、除外を付けないことを固定する。
# 空と非空の両方を見る。terraform_module_test が CI で回す。手元では terraform test -test-directory=tests でも回せる。

mock_provider "kubernetes" {}
mock_provider "helm" {}
mock_provider "null" {}

variables {
  allowed_images  = []
  kubeconfig_path = "/dev/null"
  chart_version   = "3.9.1"
  base_domain     = "example.com"
}

run "empty_lists_add_no_exclusion" {
  command = plan

  variables {
    system_namespaces     = []
    privileged_namespaces = []
  }

  assert {
    condition     = length([for p in local.validating_policies : p.metadata.name if p.metadata.name == "require-labels" && try(p.spec.matchConstraints.namespaceSelector, null) != null]) == 0
    error_message = "system_namespaces が空なのに require-labels に namespaceSelector が付いている"
  }

  assert {
    condition     = length([for p in local.validating_policies : p.metadata.name if p.metadata.name == "disallow-host-path" && try(p.spec.matchConstraints.namespaceSelector, null) != null]) == 0
    error_message = "privileged_namespaces が空なのに disallow-host-path に namespaceSelector が付いている"
  }

  assert {
    condition     = length([for p in local.kyverno_policies_manifest.items : p.metadata.name if p.metadata.name == "verify-image-signature" && try(p.spec.rules[0].exclude, null) != null]) == 0
    error_message = "system_namespaces が空なのに verify-image-signature に exclude が付いている"
  }

  assert {
    condition     = length([for p in local.validating_policies : p.metadata.name if p.metadata.name == "restrict-httproute-hostname" && try(p.spec.matchConstraints.namespaceSelector, null) != null]) == 1
    error_message = "HTTPRoute 系のポリシーのファイル側の namespaceSelector が消えている"
  }

  # 上の 2 本だけでなく、HTTPRoute 系以外の全 ValidatingPolicy（Pod Security の 10 本・-ephemeral・checks）を見る。
  # 件数も見て、対象が 0 本で alltrue が素通りするのを防ぐ。
  assert {
    condition = alltrue([
      for p in local.validating_policies : try(p.spec.matchConstraints.namespaceSelector, null) == null
      if !contains([for h in local.httproute_validating_policy_files : h.metadata.name], p.metadata.name)
    ])
    error_message = "除外リストが空なのに、HTTPRoute 系以外の ValidatingPolicy に namespaceSelector が付いている"
  }

  assert {
    condition = length(local.pod_security_policies) > 0 && length(local.check_policies) > 0 && length([
      for p in local.validating_policies : p
      if !contains([for h in local.httproute_validating_policy_files : h.metadata.name], p.metadata.name)
    ]) == 2 * length(local.pod_security_policies) + length(local.check_policies) + length(local.kong_validating_policy_files)
    error_message = "HTTPRoute 系以外の ValidatingPolicy の本数が Pod Security（元と -ephemeral）・checks・kong の合計と合わない"
  }
}

run "listed_namespaces_are_excluded" {
  command = plan

  variables {
    system_namespaces     = ["kube-public"]
    privileged_namespaces = ["kyverno"]
  }

  assert {
    condition     = length([for p in local.validating_policies : p.metadata.name if p.metadata.name == "require-labels" && contains(try(p.spec.matchConstraints.namespaceSelector.matchExpressions[0].values, []), "kube-public")]) == 1
    error_message = "system_namespaces の除外が require-labels に入っていない"
  }

  assert {
    condition     = length([for p in local.validating_policies : p.metadata.name if p.metadata.name == "disallow-host-path" && contains(try(p.spec.matchConstraints.namespaceSelector.matchExpressions[0].values, []), "kyverno")]) == 1
    error_message = "privileged_namespaces の除外が disallow-host-path に入っていない"
  }

  assert {
    condition     = length([for p in local.kyverno_policies_manifest.items : p.metadata.name if p.metadata.name == "verify-image-signature" && try(p.spec.rules[0].exclude, null) != null]) == 1
    error_message = "system_namespaces の除外が verify-image-signature に入っていない"
  }

  # Pod Security（元と -ephemeral）は privileged_namespaces だけ、checks は system_namespaces だけを除外する（取り違えない）。
  # 対象が 0 本だと alltrue が素通りするので、本数も見る。
  assert {
    condition = length(local.pod_security_policies) > 0 && length(local.pod_security_ephemeral_policies) > 0 && alltrue([
      for p in local.validating_policies : (
        contains(try(p.spec.matchConstraints.namespaceSelector.matchExpressions[0].values, []), "kyverno") &&
        !contains(try(p.spec.matchConstraints.namespaceSelector.matchExpressions[0].values, []), "kube-public")
      )
      if contains(concat([for q in local.pod_security_policies : q.metadata.name], [for q in local.pod_security_ephemeral_policies : q.metadata.name]), p.metadata.name)
    ])
    error_message = "Pod Security のポリシーの除外が privileged_namespaces になっていない"
  }

  assert {
    condition = length(local.check_policies) > 0 && alltrue([
      for p in local.validating_policies : (
        contains(try(p.spec.matchConstraints.namespaceSelector.matchExpressions[0].values, []), "kube-public") &&
        !contains(try(p.spec.matchConstraints.namespaceSelector.matchExpressions[0].values, []), "kyverno")
      )
      if contains([for q in local.check_policies : q.metadata.name], p.metadata.name)
    ])
    error_message = "checks のポリシーの除外が system_namespaces になっていない"
  }

  # 除外リストがあっても、HTTPRoute 系はファイル側の namespaceSelector（ラベル）のまま。
  assert {
    condition = length(local.httproute_validating_policy_files) > 0 && alltrue([
      for p in local.validating_policies : length(try(p.spec.matchConstraints.namespaceSelector.matchLabels, {})) > 0 && try(p.spec.matchConstraints.namespaceSelector.matchExpressions, null) == null
      if contains([for h in local.httproute_validating_policy_files : h.metadata.name], p.metadata.name)
    ])
    error_message = "除外リストが HTTPRoute 系のファイル側の namespaceSelector を上書きしている"
  }
}

# Kong のプラグインの上書きを止める検査は base_domain に依らず作る。HTTPRoute 系は base_domain が空だと作らない。
# 除外リストも namespaceSelector も付けない（KongClusterPlugin は cluster スコープで、KongPlugin はアプリの namespace）。
run "kong_policy_does_not_depend_on_base_domain" {
  command = plan

  variables {
    base_domain           = ""
    system_namespaces     = ["kube-public"]
    privileged_namespaces = ["kyverno"]
  }

  assert {
    condition = length(local.kong_validating_policy_files) > 0 && alltrue([
      for k in local.kong_validating_policy_files :
      length([for p in local.validating_policies : p if p.metadata.name == k.metadata.name && try(p.spec.matchConstraints.namespaceSelector, null) == null]) == 1
    ])
    error_message = "base_domain が空の環境で、または除外リストがある環境で、kong の ValidatingPolicy が作られない・namespaceSelector が付いている"
  }

  assert {
    condition = length([
      for p in local.validating_policies : p.metadata.name
      if contains([for h in local.httproute_validating_policy_files : h.metadata.name], p.metadata.name)
    ]) == 0
    error_message = "base_domain が空なのに HTTPRoute 系の ValidatingPolicy が作られている（kong 系と取り違えていないかを見る対照）"
  }

  # ClusterRole はポリシーより前に manifest に入る（background / reports が KongPlugin を読めるようにする）。
  assert {
    condition = length([for i, it in local.kyverno_policies_manifest.items : i if try(it.metadata.name, "") == "kyverno:view-kong-plugins"]) == 1 && (
      [for i, it in local.kyverno_policies_manifest.items : i if try(it.metadata.name, "") == "kyverno:view-kong-plugins"][0] <
      [for i, it in local.kyverno_policies_manifest.items : i if try(it.metadata.name, "") == "restrict-kong-plugin-override"][0]
    )
    error_message = "kyverno:view-kong-plugins が manifest に 1 つだけ、restrict-kong-plugin-override より前に入っていない"
  }
}
