# クラスタに接続せず、realm の合体（base + 選んだ部品）と必須検査の分岐を固定する。
mock_provider "kubernetes" {}

variables {
  enabled                     = true
  environment                 = "test"
  image                       = "adorsys/keycloak-config-cli:6.5.1-26.5.5@sha256:303b5c801fffbc34a8d47ff94bb7f00eba907418076a0061799424138ad16788"
  keycloak_service_name       = "keycloak"
  keycloak_pod_label_selector = { "app.kubernetes.io/name" = "keycloak" }
  master_frontend_url         = "http://localhost:8080"
  realm_name                  = "infra-test"
}

run "test_with_report_studio" {
  command = plan
  variables {
    clients                    = ["report-studio"]
    report_studio_external_url = "http://report-studio.example.com"
  }
  assert {
    condition = (
      toset([for c in jsondecode(kubernetes_config_map_v1.realm_config[0].data["realm.json"]).clients : c.clientId]) == toset(["kong", "report-studio"]) &&
      toset([for r in jsondecode(kubernetes_config_map_v1.realm_config[0].data["realm.json"]).roles.realm : r.name]) == toset(["report-studio-admin", "report-studio-user"]) &&
      one([for c in jsondecode(kubernetes_config_map_v1.realm_config[0].data["realm.json"]).clients : c.redirectUris[0] if c.clientId == "report-studio"]) == "http://report-studio.example.com/api/v1/auth/oidc/callback"
    )
    error_message = "report-studio を選んだ test の realm に client / ロールが揃っていない"
  }
}

# report-studio を選ばなければ、URL を渡さなくても plan が通り、client もロールも入らない。
run "test_without_parts_needs_no_url" {
  command = plan
  variables {
    clients = []
  }
  assert {
    condition = (
      toset([for c in jsondecode(kubernetes_config_map_v1.realm_config[0].data["realm.json"]).clients : c.clientId]) == toset(["kong"]) &&
      length(jsondecode(kubernetes_config_map_v1.realm_config[0].data["realm.json"]).roles.realm) == 0 &&
      !can(jsondecode(kubernetes_config_map_v1.realm_config[0].data["realm.json"]).roles.client) &&
      !can(jsondecode(kubernetes_config_map_v1.realm_config[0].data["realm.json"]).groups)
    )
    error_message = "部品なしの test の realm に report-studio が残っている / 空の groups・roles.client が出ている"
  }
}

# kong_grafana_client_secret_enabled=false（test 環境相当）では、Job 名のハッシュ入力に
# secret-source=eso 由来の要素が 1 つも増えないこと（concat の条件分岐が崩れて空文字が
# 混ざると、この 4 要素だけの join と値がずれる）。
run "job_name_stable_without_kong_grafana" {
  command = plan
  variables {
    clients = []
  }
  assert {
    condition = kubernetes_job_v1.this[0].metadata[0].name == "keycloak-config-cli-${substr(sha256(join("|", [
      kubernetes_config_map_v1.realm_config[0].data["realm.json"],
      kubernetes_config_map_v1.realm_config[0].data["master.yaml"],
      var.image,
      tostring(var.kong_grafana_client_secret_enabled),
    ])), 0, 8)}"
    error_message = "kong_grafana_client_secret_enabled=false なのに Job 名のハッシュ入力に余分な要素が混ざっている（test / GCP test で不要な Job 再作成が起きる）"
  }
}

run "selected_part_requires_url" {
  command = plan
  variables {
    clients = ["report-studio"]
  }
  expect_failures = [kubernetes_config_map_v1.realm_config]
}

run "unknown_part_is_rejected" {
  command = plan
  variables {
    clients = ["no-such-part"]
  }
  expect_failures = [var.clients]
}

run "duplicate_part_is_rejected" {
  command = plan
  variables {
    clients                    = ["report-studio", "report-studio"]
    report_studio_external_url = "http://report-studio.example.com"
  }
  expect_failures = [var.clients]
}

run "staging_with_kong_grafana" {
  command = plan
  variables {
    environment                        = "staging"
    realm_name                         = "infra-staging"
    clients                            = ["kong-grafana"]
    grafana_external_url               = "https://grafana.example.com"
    kong_grafana_client_secret_enabled = true
  }
  assert {
    condition = (
      toset([for c in jsondecode(kubernetes_config_map_v1.realm_config[0].data["realm.json"]).clients : c.clientId]) == toset(["kong", "kong-grafana", "kubernetes-staging"]) &&
      toset([for r in jsondecode(kubernetes_config_map_v1.realm_config[0].data["realm.json"]).roles.realm : r.name]) == toset(["grafana-admin", "grafana-maintainer"]) &&
      toset([for g in jsondecode(kubernetes_config_map_v1.realm_config[0].data["realm.json"]).groups : g.name]) == toset(["grafana-admin", "grafana-maintainer", "k8s-staging-admin", "k8s-staging-viewer"])
    )
    error_message = "kong-grafana を選んだ staging の realm に client / ロール / グループが揃っていない"
  }
}

# 部品は $(env:KONG_GRAFANA_CLIENT_SECRET) を参照するのに、Job がその env を渡さない組み合わせ。
run "kong_grafana_without_secret_is_rejected" {
  command = plan
  variables {
    environment          = "staging"
    realm_name           = "infra-staging"
    clients              = ["kong-grafana"]
    grafana_external_url = "https://grafana.example.com"
  }
  expect_failures = [kubernetes_config_map_v1.realm_config]
}

# 逆向き。部品を選ばないのに secret の配線（ExternalSecret / env）だけが残る組み合わせ。
run "secret_without_kong_grafana_is_rejected" {
  command = plan
  variables {
    clients                            = []
    kong_grafana_client_secret_enabled = true
  }
  expect_failures = [kubernetes_config_map_v1.realm_config]
}

# kong-kubecost（GCP test）。client と client ロール kubecost-admin が入り、realm ロールは増えない。
run "test_with_kong_kubecost" {
  command = plan
  variables {
    clients                             = ["kong-kubecost"]
    kubecost_external_url               = "http://kubecost.example.com"
    kong_kubecost_client_secret_enabled = true
    secret_store_name                   = "vault-backend"
    secret_store_ready                  = true
    vault_secret_prefix                 = "test"
  }
  assert {
    condition = (
      toset([for c in jsondecode(kubernetes_config_map_v1.realm_config[0].data["realm.json"]).clients : c.clientId]) == toset(["kong", "kong-kubecost"]) &&
      [for r in jsondecode(kubernetes_config_map_v1.realm_config[0].data["realm.json"]).roles.client["kong-kubecost"] : r.name] == ["kubecost-admin"] &&
      length(jsondecode(kubernetes_config_map_v1.realm_config[0].data["realm.json"]).roles.realm) == 0 &&
      one([for c in jsondecode(kubernetes_config_map_v1.realm_config[0].data["realm.json"]).clients : c.redirectUris[0] if c.clientId == "kong-kubecost"]) == "http://kubecost.example.com/" &&
      one([for c in jsondecode(kubernetes_config_map_v1.realm_config[0].data["realm.json"]).clients : c.secret if c.clientId == "kong-kubecost"]) == "$(env:KONG_KUBECOST_CLIENT_SECRET)" &&
      one(flatten([for c in jsondecode(kubernetes_config_map_v1.realm_config[0].data["realm.json"]).clients : [for m in c.protocolMappers : m.config["included.client.audience"] if m.protocolMapper == "oidc-audience-mapper"] if c.clientId == "kong-kubecost"])) == "kong-kubecost"
    )
    error_message = "kong-kubecost を選んだ test の realm に client / client ロール / redirect URI / secret 参照 / audience マッパーが揃っていない"
  }
}

run "kong_kubecost_requires_url" {
  command = plan
  variables {
    clients                             = ["kong-kubecost"]
    kong_kubecost_client_secret_enabled = true
    secret_store_name                   = "vault-backend"
    vault_secret_prefix                 = "test"
    secret_store_ready                  = true
  }
  expect_failures = [kubernetes_config_map_v1.realm_config]
}

# 部品は $(env:KONG_KUBECOST_CLIENT_SECRET) を参照するのに、Job がその env を渡さない組み合わせ。
run "kong_kubecost_without_secret_is_rejected" {
  command = plan
  variables {
    clients               = ["kong-kubecost"]
    kubecost_external_url = "http://kubecost.example.com"
  }
  expect_failures = [kubernetes_config_map_v1.realm_config]
}

# 逆向き。部品を選ばないのに secret の配線だけが残る組み合わせ。
run "secret_without_kong_kubecost_is_rejected" {
  command = plan
  variables {
    clients                             = []
    kong_kubecost_client_secret_enabled = true
    secret_store_name                   = "vault-backend"
    vault_secret_prefix                 = "test"
    secret_store_ready                  = true
  }
  expect_failures = [kubernetes_config_map_v1.realm_config]
}

# ClusterSecretStore が作られない構成で secret を要求すると、Job が secret を読めない。
run "kong_kubecost_secret_needs_secret_store" {
  command = plan
  variables {
    clients                             = ["kong-kubecost"]
    kubecost_external_url               = "http://kubecost.example.com"
    kong_kubecost_client_secret_enabled = true
    secret_store_name                   = "vault-backend"
    vault_secret_prefix                 = "test"
    secret_store_ready                  = false
  }
  expect_failures = [kubernetes_manifest.kong_kubecost_external_secret]
}

# secret を有効にしたのに store 名 / Vault の prefix が空だと、ExternalSecret が解決できない。
run "kong_kubecost_secret_needs_store_name" {
  command = plan
  variables {
    clients                             = ["kong-kubecost"]
    kubecost_external_url               = "http://kubecost.example.com"
    kong_kubecost_client_secret_enabled = true
    secret_store_ready                  = true
    vault_secret_prefix                 = "test"
  }
  expect_failures = [kubernetes_manifest.kong_kubecost_external_secret]
}

run "kong_kubecost_secret_needs_vault_prefix" {
  command = plan
  variables {
    clients                             = ["kong-kubecost"]
    kubecost_external_url               = "http://kubecost.example.com"
    kong_kubecost_client_secret_enabled = true
    secret_store_name                   = "vault-backend"
    secret_store_ready                  = true
  }
  expect_failures = [kubernetes_manifest.kong_kubecost_external_secret]
}

# kong-grafana の ExternalSecret / SecretStore / Vault policy は modules/kubernetes/kong-oidc-grafana
# が持つため（auth ns 専用、共有 eso-policy には入れない）、このモジュールの精査対象は
# secret_store_name / secret_store_ready / vault_secret_prefix を使う kong-kubecost 側のみ。

# 部品を 2 つ選んでも、名前が重ならなければ通る（重複検査が正常な組み合わせを止めない）。
run "two_parts_without_name_collision" {
  command = plan
  variables {
    environment                        = "staging"
    realm_name                         = "infra-staging"
    clients                            = ["kong-grafana", "report-studio"]
    grafana_external_url               = "https://grafana.example.com"
    report_studio_external_url         = "http://report-studio.example.com"
    kong_grafana_client_secret_enabled = true
  }
  assert {
    condition     = toset([for c in jsondecode(kubernetes_config_map_v1.realm_config[0].data["realm.json"]).clients : c.clientId]) == toset(["kong", "kong-grafana", "kubernetes-staging", "report-studio"])
    error_message = "部品を 2 つ選んだ realm に client が揃っていない"
  }
}

# 以下は tests/fixtures/clients の部品を使う。本物の部品を書き換えずに、precondition が止めるべき
# 部品を 1 欠陥ずつ渡す。ok は欠陥なしの対照で、ほかはどれも ok から 1 箇所だけ変えたもの。
run "fixture_ok_passes" {
  command = plan
  variables {
    client_parts_dir = "tests/fixtures/clients"
    clients          = ["ok"]
  }
  assert {
    condition = (
      toset([for c in jsondecode(kubernetes_config_map_v1.realm_config[0].data["realm.json"]).clients : c.clientId]) == toset(["kong", "fx-ok"]) &&
      toset([for g in jsondecode(kubernetes_config_map_v1.realm_config[0].data["realm.json"]).groups : g.name]) == toset(["fx-ok-group"])
    )
    error_message = "fixture の対照（ok）が通らない。下の expect_failures が別の理由で落ちている可能性がある"
  }
}

run "fixture_unknown_key_is_rejected" {
  command = plan
  variables {
    client_parts_dir = "tests/fixtures/clients"
    clients          = ["unknown-key"]
  }
  expect_failures = [kubernetes_config_map_v1.realm_config]
}

# roles.client は部品が持てる。同じ部品の client に付くなら、そのまま realm の roles.client に入る。
run "fixture_roles_client_is_merged" {
  command = plan
  variables {
    client_parts_dir = "tests/fixtures/clients"
    clients          = ["roles-client"]
  }
  assert {
    condition = (
      [for r in jsondecode(kubernetes_config_map_v1.realm_config[0].data["realm.json"]).roles.client["fx-roles-client"] : r.name] == ["fx-client-role"] &&
      length(jsondecode(kubernetes_config_map_v1.realm_config[0].data["realm.json"]).roles.realm) == 0
    )
    error_message = "部品の roles.client が realm に合体されていない（または realm ロールに混ざった）"
  }
}

# roles-client から 1 箇所だけ変えた欠陥: ロールを付ける client が realm のどこにも無い。
run "fixture_roles_client_orphan_is_rejected" {
  command = plan
  variables {
    client_parts_dir = "tests/fixtures/clients"
    clients          = ["roles-client-orphan"]
  }
  expect_failures = [kubernetes_config_map_v1.realm_config]
}

# roles-client から 1 箇所だけ変えた欠陥: base の client（kong）に部品が client ロールを付ける。
# client ロールは、その client を定義しているファイルにしか書けない。
run "fixture_roles_client_on_other_client_is_rejected" {
  command = plan
  variables {
    client_parts_dir = "tests/fixtures/clients"
    clients          = ["roles-client-other-client"]
  }
  expect_failures = [kubernetes_config_map_v1.realm_config]
}

run "fixture_client_colliding_with_base_is_rejected" {
  command = plan
  variables {
    client_parts_dir = "tests/fixtures/clients"
    clients          = ["dup-client"]
  }
  expect_failures = [kubernetes_config_map_v1.realm_config]
}

run "fixture_role_colliding_between_parts_is_rejected" {
  command = plan
  variables {
    client_parts_dir = "tests/fixtures/clients"
    clients          = ["ok", "dup-role"]
  }
  expect_failures = [kubernetes_config_map_v1.realm_config]
}

run "fixture_group_colliding_between_parts_is_rejected" {
  command = plan
  variables {
    client_parts_dir = "tests/fixtures/clients"
    clients          = ["ok", "dup-group"]
  }
  expect_failures = [kubernetes_config_map_v1.realm_config]
}

# 既定値つき・小文字の変数名・env 以外の lookup は、env の突き合わせが走査できない。
run "fixture_subst_with_default_is_rejected" {
  command = plan
  variables {
    client_parts_dir = "tests/fixtures/clients"
    clients          = ["subst-default"]
  }
  expect_failures = [kubernetes_config_map_v1.realm_config]
}

run "fixture_subst_lowercase_is_rejected" {
  command = plan
  variables {
    client_parts_dir = "tests/fixtures/clients"
    clients          = ["subst-lower"]
  }
  expect_failures = [kubernetes_config_map_v1.realm_config]
}

run "fixture_subst_non_env_lookup_is_rejected" {
  command = plan
  variables {
    client_parts_dir = "tests/fixtures/clients"
    clients          = ["subst-file"]
  }
  expect_failures = [kubernetes_config_map_v1.realm_config]
}

# 形の崩れた部品は、yamldecode 等のエラーではなく部品名を挙げた precondition で止まる。
run "fixture_malformed_empty_is_rejected" {
  command = plan
  variables {
    client_parts_dir = "tests/fixtures/clients"
    clients          = ["ok", "malformed-empty"]
  }
  expect_failures = [kubernetes_config_map_v1.realm_config]
}

run "fixture_malformed_roles_null_is_rejected" {
  command = plan
  variables {
    client_parts_dir = "tests/fixtures/clients"
    clients          = ["ok", "malformed-roles-null"]
  }
  expect_failures = [kubernetes_config_map_v1.realm_config]
}

run "fixture_malformed_no_client_id_is_rejected" {
  command = plan
  variables {
    client_parts_dir = "tests/fixtures/clients"
    clients          = ["ok", "malformed-no-client-id"]
  }
  expect_failures = [kubernetes_config_map_v1.realm_config]
}
