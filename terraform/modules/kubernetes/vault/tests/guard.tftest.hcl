# クラスタに接続せず、helm_release.this の seal の precondition が plan で落ちる／通ることを固定する。
mock_provider "kubernetes" {}
mock_provider "helm" {}
mock_provider "null" {}

variables {
  enabled                     = true
  chart_version               = "0.32.0"
  service_account_annotations = { "example.com/role" = "vault" }
  storage_class               = "standard"
  kubeconfig_path             = "/dev/null"
  unseal = {
    seal_type = "awskms"
    config    = { region = "ap-northeast-1", kms_key_id = "arn:aws:kms:ap-northeast-1:111122223333:key/example" }
  }
  extra_values_files = ["../../../charts/vault/values-staging.yaml"]
}

run "aws_staging_passes" {
  command = plan
  assert {
    condition = (
      local.ha_enabled &&
      length(regexall("seal \"awskms\"", yamldecode(helm_release.this[0].values[2]).server.ha.raft.config)) == 1
    )
    error_message = "AWS staging の raft の config に seal \"awskms\" が 1 つ入っていない"
  }
}

run "gcp_staging_passes" {
  command = plan
  variables {
    unseal = {
      seal_type = "gcpckms"
      config    = { project = "example", region = "asia-northeast1", key_ring = "kr", crypto_key = "ck" }
    }
  }
  assert {
    condition     = length(regexall("seal \"gcpckms\"", yamldecode(helm_release.this[0].values[2]).server.ha.raft.config)) == 1
    error_message = "GCP staging の raft の config に seal \"gcpckms\" が 1 つ入っていない"
  }
}

# test は standalone。コメントだけの values-test.yaml は decode の対象から外れる。
run "aws_test_passes" {
  command = plan
  variables {
    extra_values_files = ["../../../charts/vault/values-test.yaml"]
  }
  assert {
    condition     = !local.ha_enabled && length(regexall("seal \"awskms\"", local.server_config)) == 1
    error_message = "AWS test の standalone の config に seal \"awskms\" が 1 つ入っていない"
  }
}

# 断片の無い seal_type で HA を使うと seal_stanza が空になる。
run "missing_fragment_fails" {
  command = plan
  variables {
    unseal = {
      seal_type = "azurekeyvault"
      config    = { tenant_id = "t", vault_name = "v", key_name = "k" }
    }
  }
  expect_failures = [helm_release.this]
}

# 直書きに戻した。コメントに seal_stanza の語が残っていても止める。
run "literal_seal_fails" {
  command = plan
  variables {
    extra_values_files = ["./tests/fixtures/literal-seal.yaml"]
  }
  expect_failures = [helm_release.this]
}

run "double_seal_fails" {
  command = plan
  variables {
    extra_values_files = ["./tests/fixtures/double-seal.yaml"]
  }
  expect_failures = [helm_release.this]
}

run "ha_without_raft_config_fails" {
  command = plan
  variables {
    extra_values_files = ["./tests/fixtures/ha-without-raft-config.yaml"]
  }
  expect_failures = [helm_release.this]
}

run "ha_raft_disabled_fails" {
  command = plan
  variables {
    extra_values_files = ["./tests/fixtures/ha-raft-disabled.yaml"]
  }
  expect_failures = [helm_release.this]
}

run "comment_in_raft_config_passes" {
  command = plan
  variables {
    extra_values_files = ["./tests/fixtures/comment-in-raft-config.yaml"]
  }
  assert {
    condition     = length(regexall(local.seal_block_pattern, local.server_config)) == 1
    error_message = "コメント中の seal \"awskms\" を数えている"
  }
}

# test の values-awskms.yaml の seal と断片の中身がずれた。
run "standalone_seal_drift_fails" {
  command = plan
  variables {
    extra_values_files = ["./tests/fixtures/standalone-seal-drift.yaml"]
  }
  expect_failures = [helm_release.this]
}

run "gcp_test_passes" {
  command = plan
  variables {
    unseal = {
      seal_type = "gcpckms"
      config    = { project = "example", region = "asia-northeast1", key_ring = "kr", crypto_key = "ck" }
    }
    extra_values_files = []
  }
  assert {
    condition     = !local.ha_enabled && local.seal_stanza_in_server_config
    error_message = "GCP test の standalone の config の seal が断片と一致しない"
  }
}

# Azure は断片が無い（seal_stanza が空）。standalone の直書きだけで通り、中身の一致の検査は短絡する。
run "azure_test_passes" {
  command = plan
  variables {
    unseal = {
      seal_type = "azurekeyvault"
      config    = { tenant_id = "t", vault_name = "v", key_name = "k" }
    }
    extra_values_files = []
  }
  assert {
    condition = (
      !local.ha_enabled &&
      local.seal_stanza == "" &&
      length(regexall("(?m)^\\s*seal\\s+\"azurekeyvault\"", local.server_config)) == 1
    )
    error_message = "Azure test の standalone の config に seal \"azurekeyvault\" が 1 つ入っていない"
  }
}

# 無効なモジュールでは values の描画・decode を評価しない。unseal.config が空でも（templatefile がキー不足で
# 落ちる値でも）plan が通り、helm_release は作られない。
run "disabled_skips_rendering" {
  command = plan
  variables {
    enabled = false
    unseal = {
      seal_type = "awskms"
      config    = {}
    }
  }
  assert {
    condition     = length(helm_release.this) == 0 && local.values == [] && local.seal_stanza == ""
    error_message = "enabled = false なのに values を描画している"
  }
}
