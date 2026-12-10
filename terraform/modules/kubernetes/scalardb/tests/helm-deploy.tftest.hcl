# 環境と helm_deploy の組み合わせを plan で固定する（P-6）。
# test は Terraform が helm_release を持つ（true）、staging は Argo CD の Application が持つ（false）。
# 取り違えると同じ release を 2 者が管理する。クラスタには接続しない。
mock_provider "kubernetes" {}
mock_provider "helm" {}
mock_provider "http" {}
mock_provider "external" {}
mock_provider "null" {}

variables {
  enabled             = false
  chart_version       = "0.0.0"
  data_subnet_cidrs   = ["10.0.0.0/24"]
  vault_secret_prefix = "test"
  secret_store_ready  = false
}

run "test_with_helm_deploy_true_passes" {
  command = plan
  variables {
    environment = "test"
    helm_deploy = true
  }
}

run "staging_with_helm_deploy_false_passes" {
  command = plan
  variables {
    environment = "staging"
    helm_deploy = false
  }
}

# 陰性対照: staging で true の tfvars を渡すと plan が落ちる
run "staging_with_helm_deploy_true_fails" {
  command = plan
  variables {
    environment = "staging"
    helm_deploy = true
  }
  expect_failures = [var.helm_deploy]
}

# 陰性対照: test で false だと、release の持ち主がいなくなるので落ちる
run "test_with_helm_deploy_false_fails" {
  command = plan
  variables {
    environment = "test"
    helm_deploy = false
  }
  expect_failures = [var.helm_deploy]
}
