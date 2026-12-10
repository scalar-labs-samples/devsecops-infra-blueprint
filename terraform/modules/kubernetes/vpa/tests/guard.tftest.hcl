# クラスタに接続せず、terraform_data.guard の各 precondition が plan で落ちる／通ることを固定する。
# 対象は GCP test と同じ values.yaml + values-gcp.yaml。
mock_provider "kubernetes" {}
mock_provider "helm" {}

variables {
  enabled            = false
  crd_installed      = false
  extra_values_files = ["../../../charts/vpa/values-gcp.yaml"]
  namespaces = {
    "kyverno"             = { enabled = true, name = "kyverno" }
    "kong"                = { enabled = true, name = "kong" }
    "external-secrets"    = { enabled = true, name = "external-secrets" }
    "velero"              = { enabled = true, name = "velero" }
    "snapshot-controller" = { enabled = true, name = "snapshot-controller" }
    "vault"               = { enabled = true, name = "vault" }
    "auth"                = { enabled = true, name = "auth" }
    "scalardb"            = { enabled = true, name = "scalardb" }
    "monitoring"          = { enabled = true, name = "monitoring" }
    "kubecost"            = { enabled = true, name = "kubecost" }
  }
}

# 無効の間も guard は評価され、release は作らない。
run "disabled_passes" {
  command = plan
  assert {
    condition     = length(helm_release.this) == 0 && length(local.targets) == 20
    error_message = "無効なのに release がある、または対象が 20 個でない: ${length(local.targets)}"
  }
}

run "enabled_passes" {
  command = plan
  variables {
    enabled       = true
    crd_installed = true
  }
  assert {
    condition = (
      length(yamldecode(helm_release.this[0].values[1]).enabledNamespaces) == 10 &&
      length(yamldecode(helm_release.this[0].values[1]).skippedNamespaces) == 0
    )
    error_message = "全 add-on 有効で enabledNamespaces が 10 個、skippedNamespaces が空になっていない"
  }
}

# 無効な add-on はキーで skippedNamespaces に入り、name がキーと違っても止めない。
run "disabled_addon_is_skipped_by_key" {
  command = plan
  variables {
    enabled       = true
    crd_installed = true
    namespaces = {
      "kyverno"             = { enabled = true, name = "kyverno" }
      "kong"                = { enabled = true, name = "kong" }
      "external-secrets"    = { enabled = true, name = "external-secrets" }
      "velero"              = { enabled = true, name = "velero" }
      "snapshot-controller" = { enabled = true, name = "snapshot-controller" }
      "vault"               = { enabled = true, name = "vault" }
      "auth"                = { enabled = true, name = "auth" }
      "scalardb"            = { enabled = true, name = "scalardb" }
      "monitoring"          = { enabled = true, name = "monitoring" }
      "kubecost"            = { enabled = false, name = "cost" }
    }
  }
  assert {
    condition     = yamldecode(helm_release.this[0].values[1]).skippedNamespaces == ["kubecost"]
    error_message = "無効な kubecost がキーで skippedNamespaces に入っていない"
  }
}

run "override_same_key_is_not_duplicate" {
  command = plan
  variables {
    extra_values_files = ["../../../charts/vpa/values-gcp.yaml", "tests/fixtures/override-same-key.yaml"]
  }
  assert {
    condition     = length(local.targets) == 20 && local.targets["velero"].namespace == "velero"
    error_message = "同じキーの上書きで対象の数か namespace が変わった"
  }
}

run "missing_key_fails" {
  command = plan
  variables {
    namespaces = {
      "kyverno"             = { enabled = true, name = "kyverno" }
      "kong"                = { enabled = true, name = "kong" }
      "external-secrets"    = { enabled = true, name = "external-secrets" }
      "velero"              = { enabled = true, name = "velero" }
      "snapshot-controller" = { enabled = true, name = "snapshot-controller" }
      "vault"               = { enabled = true, name = "vault" }
      "auth"                = { enabled = true, name = "auth" }
      "scalardb"            = { enabled = true, name = "scalardb" }
      "monitoring"          = { enabled = true, name = "monitoring" }
    }
  }
  expect_failures = [terraform_data.guard]
}

run "new_namespace_without_row_fails" {
  command = plan
  variables {
    extra_values_files = ["../../../charts/vpa/values-gcp.yaml", "tests/fixtures/new-namespace.yaml"]
  }
  expect_failures = [terraform_data.guard]
}

run "duplicate_target_fails" {
  command = plan
  variables {
    extra_values_files = ["../../../charts/vpa/values-gcp.yaml", "tests/fixtures/duplicate-target.yaml"]
  }
  expect_failures = [terraform_data.guard]
}

run "incomplete_target_fails" {
  command = plan
  variables {
    extra_values_files = ["../../../charts/vpa/values-gcp.yaml", "tests/fixtures/incomplete-target.yaml"]
  }
  expect_failures = [terraform_data.guard]
}

run "enabled_without_crd_fails" {
  command = plan
  variables {
    enabled       = true
    crd_installed = false
  }
  expect_failures = [terraform_data.guard]
}

# 有効な add-on の name がキーと違うと、chart は対象を enabledNamespaces に見つけられず apply で落ちる。
run "enabled_addon_renamed_fails" {
  command = plan
  variables {
    namespaces = {
      "kyverno"             = { enabled = true, name = "kyverno" }
      "kong"                = { enabled = true, name = "kong" }
      "external-secrets"    = { enabled = true, name = "external-secrets" }
      "velero"              = { enabled = true, name = "velero" }
      "snapshot-controller" = { enabled = true, name = "snapshot-controller" }
      "vault"               = { enabled = true, name = "vault" }
      "auth"                = { enabled = true, name = "auth" }
      "scalardb"            = { enabled = true, name = "scalardb" }
      "monitoring"          = { enabled = true, name = "monitoring" }
      "kubecost"            = { enabled = true, name = "cost" }
    }
  }
  expect_failures = [terraform_data.guard]
}
