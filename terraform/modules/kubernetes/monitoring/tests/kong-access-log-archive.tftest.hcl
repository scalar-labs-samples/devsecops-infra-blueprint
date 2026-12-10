# クラスタに接続せず、Kong のアクセスログの 90 日の置き場へ送る設定の組み合わせを plan で固定する。
#   - 送らない環境は stabilityLevel を下げず、kong_archive の部品を作らない
#   - S3 は awss3（experimental）だけ、Cloud Logging は otlphttp + auth.google（public-preview）だけを作る
#   - kong_archive へは秘密を伏せた後（stage.replace の後の add_labels の forward_to）からしか届かない
#   - 入力の取り違え（両方・どちらも無し・空文字・権限なし）は plan で落ちる
mock_provider "kubernetes" {}
mock_provider "helm" {}

variables {
  enabled              = true
  vault_secret_prefix  = "test"
  cluster_name         = "my-infra-test-cluster"
  cloud_provider       = "aws"
  secret_store_ready   = true
  gitlab_otlp_endpoint = "https://example.invalid:14318"

  alloy_chart_version              = "1.8.1"
  node_exporter_chart_version      = "0.0.0"
  kube_state_metrics_chart_version = "0.0.0"
}

run "no_archive_stays_ga" {
  command = plan
  assert {
    condition     = yamldecode(helm_release.alloy[0].values[2]).alloy.stabilityLevel == "generally-available"
    error_message = "送らない環境で stabilityLevel が generally-available になっていない"
  }
  assert {
    condition     = length(regexall("\"kong_archive\" \\{|kong_archive\\.receiver", yamldecode(helm_release.alloy[0].values[1]).alloy.configMap.content)) == 0
    error_message = "送らない環境に kong_archive の部品が生成されている"
  }
}

run "s3_uses_awss3_only" {
  command = plan
  variables {
    kong_access_log_archive     = { s3 = { bucket = "my-infra-test-kong-access-logs", region = "ap-northeast-1" } }
    service_account_annotations = { "eks.amazonaws.com/role-arn" = "arn:aws:iam::123456789012:role/my-infra-test-alloy-irsa" }
  }
  assert {
    condition     = yamldecode(helm_release.alloy[0].values[2]).alloy.stabilityLevel == "experimental"
    error_message = "S3 に送る環境の stabilityLevel が experimental になっていない（awss3 は experimental）"
  }
  assert {
    condition = (
      strcontains(yamldecode(helm_release.alloy[0].values[1]).alloy.configMap.content, "otelcol.exporter.awss3 \"kong_archive\"") &&
      strcontains(yamldecode(helm_release.alloy[0].values[1]).alloy.configMap.content, "s3_bucket             = \"my-infra-test-kong-access-logs\"") &&
      !strcontains(yamldecode(helm_release.alloy[0].values[1]).alloy.configMap.content, "otelcol.auth.google")
    )
    error_message = "S3 の設定に awss3 とバケット名が無い、または GCP の部品が混ざっている"
  }
  assert {
    condition     = yamldecode(helm_release.alloy[0].values[2]).serviceAccount.annotations["eks.amazonaws.com/role-arn"] == "arn:aws:iam::123456789012:role/my-infra-test-alloy-irsa"
    error_message = "Alloy の ServiceAccount に IRSA の annotation が付いていない"
  }
  # kong_archive の入口は stage.replace（秘密を伏せる）より後ろにだけある
  assert {
    condition     = length(regexall("stage\\.replace[\\s\\S]*loki\\.process\\.kong_archive\\.receiver", yamldecode(helm_release.alloy[0].values[1]).alloy.configMap.content)) == 1 && length(regexall("loki\\.process\\.kong_archive\\.receiver", yamldecode(helm_release.alloy[0].values[1]).alloy.configMap.content)) == 1
    error_message = "kong_archive への forward_to が stage.replace の後の 1 か所だけになっていない"
  }
  # kong_archive の drop の範囲は、秘密を伏せる範囲（add_labels の selector）の写し。片方だけ変えると、伏せていない行が 90 日残る
  assert {
    condition = (
      strcontains(yamldecode(helm_release.alloy[0].values[1]).alloy.configMap.content, "selector = `{namespace=\"kong\", container=\"proxy\"}`") &&
      strcontains(yamldecode(helm_release.alloy[0].values[1]).alloy.configMap.content, "{namespace=~\".+\", namespace!=\"kong\"}") &&
      strcontains(yamldecode(helm_release.alloy[0].values[1]).alloy.configMap.content, "{container=~\".+\", container!=\"proxy\"}")
    )
    error_message = "kong_archive の drop の範囲（namespace=kong / container=proxy）が、秘密を伏せる範囲（add_labels の selector）と食い違っている"
  }
}

run "cloud_logging_uses_otlphttp_only" {
  command = plan
  variables {
    cloud_provider              = "gcp"
    kong_access_log_archive     = { cloud_logging = { project = "my-infra-test", log_name = "kong-access" } }
    service_account_annotations = { "iam.gke.io/gcp-service-account" = "my-infra-test-alloy-wi@my-infra-test.iam.gserviceaccount.com" }
  }
  assert {
    condition     = yamldecode(helm_release.alloy[0].values[2]).alloy.stabilityLevel == "public-preview"
    error_message = "Cloud Logging に送る環境の stabilityLevel が public-preview になっていない（auth.google は public preview）"
  }
  assert {
    condition = (
      strcontains(yamldecode(helm_release.alloy[0].values[1]).alloy.configMap.content, "set(attributes[\"gcp.log_name\"], \"kong-access\")") &&
      strcontains(yamldecode(helm_release.alloy[0].values[1]).alloy.configMap.content, "otelcol.exporter.otlphttp \"kong_archive\"") &&
      !strcontains(yamldecode(helm_release.alloy[0].values[1]).alloy.configMap.content, "otelcol.exporter.awss3")
    )
    error_message = "Cloud Logging の設定にログ名か otlphttp が無い、または S3 の部品が混ざっている"
  }
}

run "both_targets_rejected" {
  command = plan
  variables {
    kong_access_log_archive = {
      s3            = { bucket = "b", region = "ap-northeast-1" }
      cloud_logging = { project = "p", log_name = "kong-access" }
    }
    service_account_annotations = { "a" = "b" }
  }
  expect_failures = [var.kong_access_log_archive]
}

run "no_target_rejected" {
  command = plan
  variables {
    kong_access_log_archive     = {}
    service_account_annotations = { "a" = "b" }
  }
  expect_failures = [var.kong_access_log_archive]
}

run "empty_bucket_rejected" {
  command = plan
  variables {
    kong_access_log_archive     = { s3 = { bucket = "", region = "ap-northeast-1" } }
    service_account_annotations = { "a" = "b" }
  }
  expect_failures = [var.kong_access_log_archive]
}

run "blank_log_name_rejected" {
  command = plan
  variables {
    kong_access_log_archive     = { cloud_logging = { project = "p", log_name = " " } }
    service_account_annotations = { "a" = "b" }
  }
  expect_failures = [var.kong_access_log_archive]
}

# 権限（IRSA / Workload Identity）が無いまま送ると、書き込みが 403 で失敗し続けて何も残らない
run "archive_without_identity_rejected" {
  command = plan
  variables {
    kong_access_log_archive = { s3 = { bucket = "b", region = "ap-northeast-1" } }
  }
  expect_failures = [helm_release.alloy]
}

# 権限はあっても送り先と違うクラウドのキーだと、Alloy は起動しても書き込みが 403 で失敗し続ける
run "s3_with_gcp_annotation_rejected" {
  command = plan
  variables {
    kong_access_log_archive     = { s3 = { bucket = "b", region = "ap-northeast-1" } }
    service_account_annotations = { "iam.gke.io/gcp-service-account" = "x@y.iam.gserviceaccount.com" }
  }
  expect_failures = [helm_release.alloy]
}

run "cloud_logging_with_aws_annotation_rejected" {
  command = plan
  variables {
    cloud_provider              = "gcp"
    kong_access_log_archive     = { cloud_logging = { project = "p", log_name = "kong-access" } }
    service_account_annotations = { "eks.amazonaws.com/role-arn" = "arn:aws:iam::123456789012:role/x" }
  }
  expect_failures = [helm_release.alloy]
}

# キーがあっても値が空文字なら、ServiceAccount だけ作られて認証が実行時に失敗する
run "empty_role_arn_rejected" {
  command = plan
  variables {
    kong_access_log_archive     = { s3 = { bucket = "b", region = "ap-northeast-1" } }
    service_account_annotations = { "eks.amazonaws.com/role-arn" = "" }
  }
  expect_failures = [helm_release.alloy]
}

# 空白だけの値も、空文字と同じく認証が実行時に失敗する（variables.tf の validation は trimspace で弾く）
run "blank_role_arn_rejected" {
  command = plan
  variables {
    kong_access_log_archive     = { s3 = { bucket = "b", region = "ap-northeast-1" } }
    service_account_annotations = { "eks.amazonaws.com/role-arn" = " " }
  }
  expect_failures = [helm_release.alloy]
}
