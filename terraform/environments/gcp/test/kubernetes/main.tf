locals {
  # Kyverno require-labels（app / team / env）。app は各モジュールが付ける。
  infra_pod_labels = { team = "infra", env = var.environment }

  # kubeconfig は terraform_data.kubeconfig が apply のたびに生成する（本ファイル下部）。
  # kubeconfig_path を受け取るモジュールには local.kubeconfig_path ではなく
  # terraform_data.kubeconfig.output を渡すこと（生成前に kubectl が走るレースを防ぐ）。
  # kubectl を叩くのは apply 時の provisioner だけなので、kubectl の導入は .gitlab-ci.yml の
  # .gcp_terraform_k8s_vault_base（plan_refresh・apply）だけで行う。MR の plan（.gcp_terraform_k8s_base）
  # には入れない。
  kubeconfig_path = "/tmp/infra-gcp-${var.environment}.kubeconfig"
}

# tf_state_address が指す infra state が、このルートが意図するクラウドと環境の
# ものであることを確認する。
#
# check ブロックではなく postcondition なのは、check の assert 失敗が Warning に
# しかならず plan / apply とも exit 0 で進んでしまうため（Terraform 1.14.8 で実測）。
# 取り違えたまま apply すると、間違った環境の GKE クラスターと Cloud SQL に適用される。
#
# cloud と environment の両方を見る。3クラウドの test はいずれも environment = "test"
# なので、environment だけではクラウドの取り違えを 1 件も検出できない。
#
# 3クラウドが同じ platform キーを返すようになる前は、GCP が AWS / Azure に無い
# output 名（database_instance_private_ip_addresses 等）を読んでいて Unsupported
# attribute で落ちることが偶然の防御になっていたが、ガードとしては機能していなかった。
#
# config の値は data source の属性として state に平文で残る（sensitive でも消えない。実測）。
# 手元の apply は tf_state_password を渡さず null にし、http backend の既定値
# （環境変数 TF_HTTP_PASSWORD）に読ませる。長期の PAT を state に書かないため。
data "terraform_remote_state" "infra" {
  backend = "http"

  config = {
    address  = var.tf_state_address
    username = "gitlab-ci-token"
    password = var.tf_state_password != "" ? var.tf_state_password : null
  }

  lifecycle {
    # 後続 2 つは condition / error_message とも platform を展開するため、infra 未 apply 時は
    # Unsupported attribute で止まり原因が読めない。can() を先頭に置いて原因を診断に出す。
    # platform_secrets も module.platform_contract が素で参照するため同じ扱いにする。
    postcondition {
      condition     = can(self.outputs.platform.cloud_provider) && can(self.outputs.platform_secrets)
      error_message = "infra state に platform / platform_secrets output がありません。environments/gcp/test/infra を先に apply してください（infra/README.md「kubernetes レイヤーとの依存関係」）。"
    }
    postcondition {
      condition     = self.outputs.platform.cloud_provider == var.cloud
      error_message = "tf_state_address が指す infra state の cloud_provider (${self.outputs.platform.cloud_provider}) が terraform.tfvars の cloud (${var.cloud}) と一致しません。TF_VAR_tf_state_address を確認してください。"
    }
    postcondition {
      condition     = self.outputs.platform.environment == var.environment
      error_message = "tf_state_address が指す infra state の environment (${self.outputs.platform.environment}) が var.environment (${var.environment}) と一致しません。TF_VAR_tf_state_address を確認してください。"
    }
    # module.gcp_vault_auth の bound_service_accounts 3 本。存在しないときの Unsupported attribute は
    # 属性名しか出ないので、platform と同じく診断に寄せる。try() の "" と空文字 output と
    # 形の壊れた値を同じ 1 本で落とすため、存在ではなく SA メールの形で判定する。
    postcondition {
      condition = alltrue([
        for name in ["ci_plan_refresh_sa_email", "ci_apply_sa_email", "bastion_service_account_email"] :
        can(regex("^[a-z0-9-]+@[a-z0-9-]+\\.iam\\.gserviceaccount\\.com$", try(self.outputs[name], "")))
      ])
      error_message = "infra state の Vault GCP auth 用 output（ci_plan_refresh_sa_email / ci_apply_sa_email / bastion_service_account_email）が無いか SA メールの形になっていません。environments/gcp/test/infra を先に apply してください。"
    }
  }
}

# platform 契約の型検査。infra 層の platform / platform_secrets の
# キー欠落・型不一致をここで plan エラーとして検出する。
module "platform_contract" {
  source = "../../../../modules/contracts/platform"

  platform         = data.terraform_remote_state.infra.outputs.platform
  platform_secrets = data.terraform_remote_state.infra.outputs.platform_secrets
}

# ============================================================
# ホストベース公開のレコード
# GKE の L4 LB は IP を返すため AWS の CNAME に対して A レコード。
# Kong は apply-kong.sh が所有し「居ない」期間があるため、検査は count 内の precondition に置く。
# ============================================================

# 初回構築は Kong 未適用で precondition が止めるため、false で建ててから apply-kong.sh 後に戻す（README）。
locals {
  kong_wildcard_record_enabled = local.base_domain != "" && var.kong_wildcard_record_enabled
}

# 戻し忘れると A レコードが消えたままになるため、止めずに plan / apply で警告だけ出す。
check "kong_wildcard_record_disabled" {
  assert {
    condition     = local.base_domain == "" || var.kong_wildcard_record_enabled
    error_message = "kong_wildcard_record_enabled = false のため *.${local.base_domain} の A レコードを作っていません（あれば削除します）。Kong を適用したら素の apply で戻してください（README）。"
  }
}

# enabled はレコードの count と同じ式にする。
module "kong_ingress_address" {
  source = "../../../../modules/kubernetes/kong-ingress-address"

  enabled      = local.kong_wildcard_record_enabled
  address_kind = "ipv4"
  gateway_name = "kong" # kubernetes/test/kong/base/gateway.yaml の metadata.name
  failure_hint = "Kong 未適用の初回構築か Kong を消している間なら -var kong_wildcard_record_enabled=false で apply し、Kong を適用したら素の apply に戻してください（README）。"
}

locals {
  kong_lb_ip = module.kong_ingress_address.address

  # infra 未 apply なら "" に倒して precondition で理由を出す。
  kong_zone_name = try(data.terraform_remote_state.infra.outputs.kong_zone_name, "")

  kong_zone_name_ok         = can(regex("^[a-z0-9-]+$", local.kong_zone_name))
  kong_zone_missing_message = "infra state の kong_zone_name output が無いかゾーン名の形になっていません（値: \"${local.kong_zone_name}\"）。environments/gcp/test/infra（dns.tf）を先に apply してください。"
}

# *.base_domain → Kong の L4 LB。Gateway 再作成で IP が変わるので TTL は短く。
resource "google_dns_record_set" "kong" {
  count = local.kong_wildcard_record_enabled ? 1 : 0

  managed_zone = local.kong_zone_name
  name         = "*.${local.base_domain}."
  type         = "A"
  ttl          = 60
  rrdatas      = [local.kong_lb_ip]

  lifecycle {
    precondition {
      condition     = local.kong_zone_name_ok
      error_message = local.kong_zone_missing_message
    }

    precondition {
      condition     = module.kong_ingress_address.diagnosis == ""
      error_message = module.kong_ingress_address.diagnosis
    }
  }
}

# 全 CA の発行を禁止する。test は TLS を使わず、HTTP:80 の LB 経由で HTTP-01 を通されうるため。
# Kong に依存しないので kong_wildcard_record_enabled では外さない。
# ⚠️ test に TLS を入れるときは letsencrypt.org の許可に変えること。
resource "google_dns_record_set" "kong_caa" {
  count = local.base_domain != "" ? 1 : 0

  managed_zone = local.kong_zone_name
  name         = "${local.base_domain}."
  type         = "CAA"
  ttl          = 300
  rrdatas      = ["0 issue \";\""]

  lifecycle {
    precondition {
      condition     = local.kong_zone_name_ok
      error_message = local.kong_zone_missing_message
    }
  }
}

# ============================================================
# Vault の KV を読む release
# KV とロールは k8s 層が立てた Vault に人が入れるため、更地の 1 回目の apply では読めない。
# atomic の helm release が timeout（最大 20 分）してロールバックするので、その apply だけ外す。
# ============================================================

locals {
  vault_consumer_charts = ["scalardb", "scalardb_analytics", "keycloak", "monitoring"]

  # chart ごとの有効・無効。release を作るかどうかはこちらで判定する（var.helm_charts を直接見ない）。
  chart_enabled = {
    for k, v in var.helm_charts : k => v.enabled && (var.vault_consumers_enabled || !contains(local.vault_consumer_charts, k))
  }
}

# 戻し忘れると release が消えたままになるため、止めずに plan / apply で警告だけ出す。
# root token 無しで false を渡す経路（CI）は variables.tf の validation が止める。
check "vault_consumers_disabled" {
  assert {
    condition     = var.vault_consumers_enabled
    error_message = "vault_consumers_enabled = false のため ${join(" / ", local.vault_consumer_charts)} の release を作っていません（あれば削除します）。Vault に KV とロールを入れたら素の apply で戻してください（README）。"
  }
}

# kyverno / external-secrets / gateway-api-crds モジュールが local-exec で kubectl を叩くため、
# providers.tf と同じ材料（endpoint / CA / token）を kubeconfig の形で書き出す。
#
# AWS / Azure は CI の before_script で kubeconfig を作るが、GCP だけ Terraform 内で生成する。
# gcloud が入った .gcp_terraform_k8s_vault_base（plan_refresh / apply 専用）でも、
# それは port-forward 専用の kubeconfig（providers.tf 参照）でこの local-exec 用とは別物な上、
# ローカル実行は gcloud に依らず動かしたいため、生成は変えず Terraform 内に残す。
#
# 副作用: plan_refresh / apply の2ジョブには gcloud get-credentials が書く既定 kubeconfig
# （~/.kube/config）も存在する（MR の plan には gcloud が無く存在しない）。--kubeconfig を
# 書き忘れた local-exec があると、この2ジョブでは黙って既定 kubeconfig に繋がって成功する。
# kyverno / external-secrets / gateway-api-crds / vault は明示済み
# （scalardb は未確認だったため別に切り出した）。
#
# トークンを command 引数に埋め込むと state に平文で記録されるため environment ブロック経由で渡す。
# local_file を使わないのも同じ理由（content が state に保存される）。
#
# triggers_replace を endpoint / CA にすると、値がクラスター再作成時しか変わらないため初回 apply
# 以降 provisioner が再実行されない。一方 kubeconfig の実体は /tmp（CI では毎ジョブ揮発、ローカル
# では残るがトークンが約1時間で失効）にあるため、apply のたびに作り直す必要がある。
# gateway-api-crds が always_run = timestamp() で毎回 kubectl を叩くのと同じ理由。
# 副作用として plan には常にこのリソースの置換が表示される（意図した挙動）。
#
# null_resource + depends_on ではなく terraform_data を使うのは、パスを output として渡すことで
# 依存が暗黙に張られ、モジュール追加時の depends_on 書き忘れ（エラーにならずレースになる）を
# 構造的に防げるため。
#
# 消費側 3 モジュールは enabled でゲートされているが、このリソース自体はゲートしない。
# kubectl を手で叩く用途にも使うため、helm_charts の有効・無効で kubeconfig の有無を変えない。
resource "terraform_data" "kubeconfig" {
  input            = local.kubeconfig_path
  triggers_replace = timestamp()

  provisioner "local-exec" {
    # トークンを command に直接埋め込むと state に平文記録されるため environment 経由で渡す。
    #
    # 注意: <<-EOT は全行の最小インデント分を除去する。除去後に内側ヒアドキュメントの終端
    #       KUBECONFIG が列 0 に無いと、シェルは終端を認識できず後続行まで kubeconfig に
    #       書き込む（終了コード 0 のまま壊れた kubeconfig ができ、apply も通ってしまう）。
    #       下の YAML 部分と KUBECONFIG 行はインデントしないこと。
    command = <<-EOT
      set -e
      # environment に sensitive な値が入るため provisioner の出力は全て抑止される。
      # トークンが空のまま進むと後段の kubectl が 401 で落ちるだけになるので、
      # 原因を終了コードで示せるようここで止める（64 = CLUSTER_TOKEN が空）。
      [ -n "$CLUSTER_TOKEN" ] || exit 64
      # kubeconfig にはクラスターアクセストークンが平文で入るため所有者のみに制限する。
      # umask は新規作成時、chmod はフォールバック。
      umask 077
      # 出力先は予測可能な /tmp の固定パス。cat > はシンボリックリンクを辿って書き込むため、
      # 事前に張られたリンク経由でトークンを外へ書き出さないよう実体を消してから新規作成する。
      rm -f "$KUBECONFIG_PATH"
      cat > "$KUBECONFIG_PATH" << KUBECONFIG
apiVersion: v1
kind: Config
clusters:
- cluster:
    server: $CLUSTER_ENDPOINT
    certificate-authority-data: $CLUSTER_CA
  name: gke-cluster
contexts:
- context:
    cluster: gke-cluster
    user: gke-user
  name: gke-context
current-context: gke-context
users:
- name: gke-user
  user:
    token: $CLUSTER_TOKEN
KUBECONFIG
      chmod 600 "$KUBECONFIG_PATH"
    EOT

    environment = {
      KUBECONFIG_PATH  = local.kubeconfig_path
      CLUSTER_ENDPOINT = module.platform_contract.platform_secrets.kubernetes_host
      CLUSTER_CA       = module.platform_contract.platform_secrets.kubernetes_ca
      CLUSTER_TOKEN    = data.google_client_config.default.access_token
    }
  }

  provisioner "local-exec" {
    when    = destroy
    command = "rm -f '${self.input}' || true"
  }
}

module "kubernetes_kyverno" {
  source     = "../../../../modules/kubernetes/kyverno"
  pod_labels = local.infra_pod_labels

  enabled                = var.helm_charts.kyverno.enabled
  chart_version          = var.helm_charts.kyverno.version
  allowed_images         = var.helm_charts.kyverno.allowed_images
  policy_failure_actions = try(var.helm_charts.kyverno.policy_failure_actions, {})
  policy_exceptions      = var.helm_charts.kyverno.policy_exceptions
  # try で既定 [] にしない（キーの打ち間違いで、写しが 0 本のまま plan が通るため）。tfvars に必ず書く。
  audit_exceptions = var.helm_charts.kyverno.audit_exceptions
  kubeconfig_path  = terraform_data.kubeconfig.output
  # ノードプール向けの 4 本を作る。対象は namespace のラベル example.io/node-pool で決まる。GKE は
  # cluster autoscaler なので、Job を退避から守る annotation だけ Karpenter のものから切り替える。
  # 今ラベルを付けているのは、下の kubernetes_namespace.node_pool_check の検証用 namespace だけ。
  node_provisioner = "cluster-autoscaler"
  # これが無いと HTTPRoute 系のポリシー（hostname 制限・hostname 注入・認証プラグイン必須化・
  # IP 制限必須化）が 1 本も生成されない（モジュール側で var.base_domain != "" に
  # ゲートされているため）。AWS test と同じ配線。
  base_domain = local.base_domain
  # values-test.yaml の node-role: system は GKE システムノードプールのラベルと一致するため追加設定不要。
  extra_values_files = ["${path.module}/../../../../charts/kyverno/values-test.yaml"]
}

# ノードプール向けの 4 本の検証用 namespace。実 workload の無い namespace に example.io/node-pool を付けて、
# Pod への nodeSelector / toleration の注入、requests / limits の検査、Job の退避の抑止が効くかを確かめる。
# GCP test のノードプールには workload-type ラベルと taint がまだ無いので、実 workload の
# namespace に付けると新しい Pod が Pending になる。プールにラベルと taint が付いた後で、実 workload は
# apps.tf（今は無い。作るときは AWS test と同じ形にする。aws/test/kubernetes/apps.tf）の node_pool で付ける。
# ⚠️ 以前の作業で手で作った同名の namespace が残っていると、create が already exists で落ちる。
# 先に terraform import するか、手で作った namespace を消してから apply する。
# node_provisioner を後で null に戻しても、作った 4 本はクラスタに残る（kubectl apply は prune しない）。
# 消すときは policies/README.md の手順で手で消す。
resource "kubernetes_namespace" "node_pool_check" {
  for_each = var.helm_charts.kyverno.enabled ? {
    "kyverno-sched-check-app"    = "app"
    "kyverno-sched-check-scalar" = "scalar"
  } : {}

  metadata {
    name   = each.key
    labels = { "example.io/node-pool" = each.value }
  }

  depends_on = [module.kubernetes_kyverno]
}

module "gateway_api_crds" {
  source = "../../../../modules/kubernetes/gateway-api-crds"

  enabled             = var.helm_charts.kong_operator.enabled
  gateway_api_version = var.gateway_api_crds_version
  kubeconfig_path     = terraform_data.kubeconfig.output
}

module "kubernetes_kong" {
  source     = "../../../../modules/kubernetes/kong"
  pod_labels = local.infra_pod_labels

  enabled       = var.helm_charts.kong_operator.enabled
  chart_version = var.helm_charts.kong_operator.version
  # GKE は Spot ノードに taint を付けない（実測で taints: <none>）。values-gcp.yaml の
  # gke-spot toleration は効いていないが害も無い。詳細はそのファイルのコメント。
  extra_values_files = ["${path.module}/../../../../charts/kong/values-gcp.yaml"]

  depends_on = [module.kubernetes_kyverno, module.gateway_api_crds]
}
# DataPlane / GatewayConfiguration は kubernetes/test/kong/overlays/gcp が担当し、
# scripts/setup-gcp-test.sh の apply-kong ステップ（kubectl apply）が適用する。
# Operator と DataPlane の適用者を分けているのは意図的な段階導入で、本 module の
# depends_on は変えない。

module "kubernetes_external_secrets" {
  source     = "../../../../modules/kubernetes/external-secrets"
  pod_labels = local.infra_pod_labels

  enabled         = var.helm_charts.external_secrets.enabled
  chart_version   = var.helm_charts.external_secrets.version
  kubeconfig_path = terraform_data.kubeconfig.output
  extra_values_files = [
    "${path.module}/../../../../charts/external-secrets/values-test.yaml",
  ]
  # Secret Manager を読むための Workload Identity。値は infra 層が組む。
  # workload_identities から external_secrets が消えると空 map に倒れる。
  service_account_annotations = module.platform_contract.platform.workload_identity.annotations["external_secrets"]

  # GCP では kong-operator の ValidatingWebhook は charts/kong/values.yaml で無効化済みのため
  # Service 作成が webhook に阻害されることはない。依存は運用上の起動順序付けのみ。
  depends_on = [module.kubernetes_kyverno, module.kubernetes_kong]
}

locals {
  # ClusterSecretStore の spec.conditions。空のままだと ESO 既定の
  # 「全 namespace から参照可能」になる。変更時は、各 ExternalSecret が読む namespace との食い違いも確認する。
  eso_allowed_namespaces = [
    "auth", # modules/kubernetes/keycloak
    # modules/kubernetes/keycloak-config-cli（同じ auth namespace。ExternalSecret は kong-kubecost を選ぶ環境だけが作る）
    "kong",       # kubernetes/test/kong/components/konnect/konnect-auth.yaml, e2e-test-secret.yaml
    "kubecost",   # modules/kubernetes/kubecost（kong-oidc-kubecost を Kong の openid-connect 用に同期。kong_gateway を渡す環境だけが作る）
    "monitoring", # modules/kubernetes/monitoring
    # enabled = false でも要る。許可する namespace は、モジュール呼び出し（source =）の有無で
    # 決めているため。scalardb を諦めるときはこの行も消す。
    "scalardb", # modules/kubernetes/scalardb
    # enabled = false でも要る（同上）。scalardb-analytics を諦めるときはこの行も消す。
    "scalardb-analytics", # modules/kubernetes/scalardb-analytics
  ]
}

module "kubernetes_vault" {
  source = "../../../../modules/kubernetes/vault"

  enabled       = var.helm_charts.vault.enabled
  chart_version = var.helm_charts.vault.version

  unseal                      = module.platform_contract.platform.unseal
  service_account_annotations = module.platform_contract.platform.workload_identity.annotations["vault"]
  pod_labels                  = local.infra_pod_labels
  storage_class               = module.platform_contract.platform.storage_class

  kubeconfig_path     = terraform_data.kubeconfig.output
  eso_helm_release_id = module.kubernetes_external_secrets.helm_release_id

  # module.vault はここでは module.kubernetes_vault に depends_on していないため、
  # 逆方向にこの出力を参照しても循環依存にならない（AWS test と同じ理由）。
  vault_kubernetes_auth_backend_path = module.vault.kubernetes_auth_backend_path

  allowed_namespaces = local.eso_allowed_namespaces

  # kong-operator の ValidatingWebhook が Service 作成時に呼ばれるため先に起動する必要がある
  # ClusterSecretStore は ESO の CRD のため ESO が先にインストールされている必要がある
  # Kyverno の webhook が登録されてからワークロードを起動する
  depends_on = [module.kubernetes_kyverno, module.kubernetes_kong, module.kubernetes_external_secrets]
}

module "vault" {
  source = "../../../../modules/vault"

  enabled            = var.helm_charts.vault.enabled
  environment        = var.environment
  enable_plan_policy = true # GCP は plan(refresh) と apply の role を分離済み
}

# GCP Auth Method（gitlab_ci / gitlab_ci_plan / operator role）。modules/vault から切り出し。
# module.vault の後は policy 名の参照で決まるが、Vault 本体の後は depends_on でしか保証されない。
# module.vault 側は module.kubernetes_vault が output を読むため depends_on を付けられない（循環）。
module "gcp_vault_auth" {
  source = "../../../../modules/gcp/vault-auth"

  enabled                    = var.helm_charts.vault.enabled
  environment                = var.environment
  gitlab_ci_policy_name      = module.vault.gitlab_ci_policy_name
  gitlab_ci_plan_policy_name = module.vault.gitlab_ci_plan_policy_name
  operator_policy_name       = module.vault.operator_policy_name

  project_id = var.project_id
  # 3本とも infra 層の output が単一ソース。ここに命名規則を書き写すと、infra 側を
  # 改名しても plan / validate は通ったまま Vault の login だけが実行時に落ちる。
  gitlab_runner_plan_refresh_service_account = data.terraform_remote_state.infra.outputs.ci_plan_refresh_sa_email
  gitlab_runner_apply_service_account        = data.terraform_remote_state.infra.outputs.ci_apply_sa_email
  bastion_service_account                    = data.terraform_remote_state.infra.outputs.bastion_service_account_email

  depends_on = [module.kubernetes_vault]
}

# modules/vault の GCP Auth Method を modules/gcp/vault-auth に切り出した移動。
moved {
  from = module.vault.vault_gcp_auth_backend.gcp[0]
  to   = module.gcp_vault_auth.vault_gcp_auth_backend.gcp[0]
}
moved {
  from = module.vault.vault_gcp_auth_backend_role.gitlab_ci[0]
  to   = module.gcp_vault_auth.vault_gcp_auth_backend_role.gitlab_ci[0]
}
moved {
  from = module.vault.vault_gcp_auth_backend_role.gitlab_ci_plan[0]
  to   = module.gcp_vault_auth.vault_gcp_auth_backend_role.gitlab_ci_plan[0]
}
moved {
  from = module.vault.vault_gcp_auth_backend_role.operator[0]
  to   = module.gcp_vault_auth.vault_gcp_auth_backend_role.operator[0]
}

locals {
  # base_domain は infra 層が宣言する（platform 契約 platform.dns.base_domain）。ここは読むだけ。
  # 空文字への分岐は AWS test と同じ形で残している（infra 側の validation で空は弾かれるが、
  # 契約を別の値で差し替えた環境でも壊れた URL を作らないため）。
  base_domain    = module.platform_contract.platform.dns.base_domain
  app_subdomains = { keycloak = "keycloak", kubecost = "kubecost" }

  keycloak_external_url = local.base_domain == "" ? "" : "http://${local.app_subdomains.keycloak}.${local.base_domain}"

  # kubecost UI を Kong + Keycloak で公開する。URL が組めない（base_domain が空）ときは
  # 公開しないので、client 部品も secret の同期も選ばない（選ぶと空 URL で plan が止まる）。
  # Keycloak を作らない apply（vault_consumers_enabled = false を含む）では client も issuer も無いので公開しない。
  kubecost_exposed      = local.chart_enabled.kubecost && local.chart_enabled.keycloak && local.base_domain != ""
  kubecost_external_url = local.kubecost_exposed ? "http://${local.app_subdomains.kubecost}.${local.base_domain}" : ""

  # realm 名は keycloak-config-cli の realm-config/base/<environment>.yaml.tpl 内の realm と一致させる。
  keycloak_realm = "infra-test"

  # Admin Console の port-forward 先。AWS test と同じ 8080（踏み台経路は AWS が SSM、
  # GCP は IAP で異なる）。
  # Keycloak の --hostname-admin と keycloak-config-cli の master realm frontendUrl は
  # 同じ値でなければならない。両方をここから配る。
  keycloak_admin_console_url = "http://localhost:8080"
}

module "kubernetes_keycloak" {
  source     = "../../../../modules/kubernetes/keycloak"
  pod_labels = local.infra_pod_labels

  enabled       = local.chart_enabled.keycloak
  chart_version = var.helm_charts.keycloak.version
  # モジュールの description は "RDS ホスト名" だが、GCP では Cloud SQL の PSC コンシューマ
  # 内部 IP が入る（scalardb と同じ経路。JDBC URL は IP でも成立する）。
  app_db_address      = module.platform_contract.platform_secrets.database_endpoints["app-db"]
  app_db_port         = module.platform_contract.platform.databases["app-db"].port
  data_subnet_cidrs   = module.platform_contract.platform.network.database_egress_cidrs
  vault_secret_prefix = var.environment

  # HTTPRoute の hostnames は書かない。Kyverno の inject-httproute-hostname が
  # namespace ラベル example.io/subdomain から <subdomain>.base_domain を注入する。
  # そのポリシーは module.kubernetes_kyverno の base_domain が非空のときだけ生成される。
  # 下の depends_on（kyverno）に加えて、kyverno モジュール側が webhook 登録まで待つため
  # （kubectl wait、modules/kubernetes/kyverno/main.tf）、ポリシーが新規作成される apply
  # では注入されない窓に入らない。既存ポリシーを更新するだけの apply では待ちが即座に
  # 抜けるため（モジュール側の注記）、式を変えたときは apply 後に hostnames を確認する。
  kong_gateway          = local.base_domain == "" ? null : { subdomain = local.app_subdomains.keycloak }
  keycloak_external_url = local.keycloak_external_url
  manage_httproute      = local.base_domain != ""
  realm_name            = local.keycloak_realm

  # --hostname-admin。下の config_cli の master_frontend_url はこのモジュールの
  # output から受け取るので、2 箇所がズレることはない。
  admin_console_url = local.keycloak_admin_console_url

  # GCP test には現時点で OIDC Relying Party になるアプリが無いため空のまま。
  oidc_client_namespaces = []

  secret_store_name  = module.kubernetes_vault.secret_store_name
  secret_store_ready = var.helm_charts.external_secrets.enabled && var.helm_charts.vault.enabled

  # ExternalSecret（external-secrets.io/v1）の CRD が必要なため ESO に依存させる。
  # ClusterSecretStore が無いと ExternalSecret の解決に失敗するため vault にも依存させる。
  # base_domain が入ると HTTPRoute（gateway.networking.k8s.io/v1）を作るため、CRD を入れる
  # gateway_api_crds と parentRefs の宛先である kong にも依存させる（更地 apply で
  # kubernetes_manifest が plan 時に型を引けずに落ちるのを防ぐ）。
  depends_on = [
    module.kubernetes_kyverno,
    module.gateway_api_crds,
    module.kubernetes_kong,
    module.kubernetes_external_secrets,
    module.kubernetes_vault,
  ]
}

module "kubernetes_keycloak_config_cli" {
  source     = "../../../../modules/kubernetes/keycloak-config-cli"
  pod_labels = local.infra_pod_labels

  enabled                     = local.chart_enabled.keycloak
  namespace                   = module.kubernetes_keycloak.namespace
  environment                 = var.environment
  image                       = var.keycloak_config_cli_image
  keycloak_service_name       = module.kubernetes_keycloak.service_name
  keycloak_pod_label_selector = module.kubernetes_keycloak.pod_label_selector

  # Keycloak の --hostname-admin と同じ値でなければならない。リテラルを書かず
  # keycloak モジュールの output から受け取ることで、片方だけ変わる余地を無くす。
  master_frontend_url = module.kubernetes_keycloak.admin_console_url

  realm_name = local.keycloak_realm

  # 使う client 部品（realm-config/clients/<名前>.yaml.tpl）。GCP test にはアプリを載せない
  # （Phase D の完了条件が app-onboarding / apps.tf を除外）ので report-studio は選ばない。
  # 選ばない部品の *_URL は要求されないため、ダミー URL は要らない。
  # kong-kubecost は kubecost を公開するときだけ（AWS test の realm には入らない）。
  clients = local.kubecost_exposed ? ["kong-kubecost"] : []

  # kong-kubecost の client_secret は ESO で auth ns に同期する（GCP test に CSI は無い）。
  # 元は Vault の secret/test/kong-oidc-kubecost（手で投入。apply より前に入れておくこと）。
  kubecost_external_url               = local.kubecost_external_url
  kong_kubecost_client_secret_enabled = local.kubecost_exposed
  vault_secret_prefix                 = var.environment
  secret_store_name                   = module.kubernetes_vault.secret_store_name
  secret_store_ready                  = var.helm_charts.external_secrets.enabled && var.helm_charts.vault.enabled

  # 作るのは ConfigMap / ServiceAccount / Job と NetworkPolicy（いずれも組み込み API）のほか、
  # kong-kubecost の secret 同期の ExternalSecret（ESO の CRD を要る）。
  # ESO / Gateway API への依存は keycloak モジュール経由で足りる。ClusterSecretStore の
  # 作成元（module.kubernetes_vault）と、ESO に kong-oidc-kubecost の read を与える
  # policy（module.vault）には明示的に依存させる（policy より先に同期すると権限不足で失敗する）。
  depends_on = [module.kubernetes_keycloak, module.kubernetes_vault, module.vault]
}

# infra 層の scalardb_analytics_enabled が false のまま kubernetes 層だけ true にすると、
# Service に渡す予約 IP が無いまま有効化される。GSA の無い有効化（メータリングの書き込みだけが
# 実行時に失敗する）も止める。GSA は workload_identities に静的に足すもので
# scalardb_analytics_enabled に連動しないため、(1) だけでは止まらない（docs/gcp/design/analytics.md の「整合を plan で止める」）。
# 逆向き（IP や GSA があって kubernetes 側が無効）は止めない。
# (3)(4)(5) は Server の版を 3 か所（image_tag / Dataproc の Spark コネクタ / Kyverno の許可）と CLI の許可で照合する。
# chart の appVersion に任せると、chart を上げたときに Server だけ版が変わりコネクタとずれる。
# prefix の検査は、values で metering.storage.prefix を設定していないことを見る。infra 層の current だけの
# objectUser の条件式はバケット直下の current を決め打ちしており、prefix を足すと外れて翌月の最初の書き込みまで
# 403 が出ない。properties はこのファイルだけが持つ（GCP test は extra_values_files を渡していない）ので、見るのはここだけ。
# module ブロックは lifecycle.precondition を持てないため terraform_data に載せ、
# module.kubernetes_scalardb_analytics から depends_on する（AWS と同じ形）。
locals {
  scalardb_analytics_env_values_path = "${path.module}/../../../../charts/scalardb-analytics/values-test-gcp.yaml"
}

resource "terraform_data" "scalardb_analytics_infra_kubernetes_parity_guard" {
  count = local.chart_enabled.scalardb_analytics ? 1 : 0

  lifecycle {
    precondition {
      condition     = data.terraform_remote_state.infra.outputs.scalardb_analytics_enabled
      error_message = "helm_charts.scalardb_analytics.enabled が true ですが、infra 層の scalardb_analytics_enabled が false です（予約 IP が無い）。両方の terraform.tfvars を一致させてください。"
    }
    precondition {
      condition     = contains(keys(module.platform_contract.platform.workload_identity.annotations["scalardb_analytics"]), "iam.gke.io/gcp-service-account")
      error_message = "helm_charts.scalardb_analytics.enabled が true ですが、メータリング用 GSA がありません（platform.workload_identity.annotations[\"scalardb_analytics\"] が空）。infra 層の workload_identities.scalardb_analytics を足して apply してください。"
    }
    # 出力が無い（infra 未 apply）も不一致として止める。
    precondition {
      condition     = try(data.terraform_remote_state.infra.outputs.scalardb_analytics_server.spark_connector_version, null) == var.helm_charts.scalardb_analytics.image_tag
      error_message = "helm_charts.scalardb_analytics.image_tag（${var.helm_charts.scalardb_analytics.image_tag}）と infra 層の dataproc.analytics_spark_connector_version（output scalardb_analytics_server.spark_connector_version）が一致しません。infra が未 apply なら先に apply し、版を変えるなら両方の terraform.tfvars を直してください。"
    }
    precondition {
      condition     = contains(var.helm_charts.kyverno.allowed_images, "ghcr.io/scalar-labs/scalardb-analytics-server-byol:${var.helm_charts.scalardb_analytics.image_tag}")
      error_message = "helm_charts.kyverno.allowed_images に ghcr.io/scalar-labs/scalardb-analytics-server-byol:${var.helm_charts.scalardb_analytics.image_tag} がありません。image_tag と同じタグを許可してください。"
    }
    # CLI は digest まで固定するので、版の前方一致で見る（digest の一致は spec が照合する）。
    precondition {
      condition     = anytrue([for i in var.helm_charts.kyverno.allowed_images : startswith(i, "ghcr.io/scalar-labs/scalardb-analytics-cli:${var.helm_charts.scalardb_analytics.image_tag}@sha256:")])
      error_message = "helm_charts.kyverno.allowed_images に ghcr.io/scalar-labs/scalardb-analytics-cli:${var.helm_charts.scalardb_analytics.image_tag}@sha256:... がありません。register-analytics-datasource の ANALYTICS_CLI_IMAGE と同じ文字列を許可してください。"
    }
    precondition {
      condition     = length(regexall("(?m)^[[:space:]]*scalar[.]db[.]analytics[.]server[.]metering[.]storage[.]prefix[[:space:]]*=", file(local.scalardb_analytics_env_values_path))) == 0
      error_message = "values-test-gcp.yaml で metering.storage.prefix が設定されています。current が <prefix>/current に移り、modules/gcp/storage の analytics_metering_current_overwrite の条件式（バケット直下の current）と合わなくなります。条件式を直してから、この検査も直してください。"
    }
  }
}

module "kubernetes_scalardb_analytics" {
  source     = "../../../../modules/kubernetes/scalardb-analytics"
  pod_labels = local.infra_pod_labels

  enabled       = local.chart_enabled.scalardb_analytics
  chart_version = var.helm_charts.scalardb_analytics.version

  environment = var.environment
  # Cloud SQL は PSC 経由。接続先は platform 契約の platform_secrets.database_endpoints（sensitive）から取る。
  analytics_catalog_db_address = module.platform_contract.platform_secrets.database_endpoints["analytics-catalog-db"]
  analytics_catalog_db_port    = module.platform_contract.platform.databases["analytics-catalog-db"].port
  # GCP は null。Cloud SQL に RDS の CA は無く、JDBC は NonValidatingFactory を使う。
  # 明示的に渡すのは AWS 側と経路を揃え、platform 契約の値が実際に消費されるようにするため。
  rds_ca_bundle_url = module.platform_contract.platform.databases["analytics-catalog-db"].ca_bundle_url
  data_subnet_cidrs = module.platform_contract.platform.network.database_egress_cidrs
  # Dataproc ワーカーは private サブネットにいる。NetworkPolicy の ingress 許可に使う。
  vpc_cidr            = module.platform_contract.platform.network.cluster_cidr
  vault_secret_prefix = var.environment

  # メータリング用 GSA（infra の workload_identities.scalardb_analytics）。無いと infra 側のフォールバックで空 map になる。
  # 消費側で lookup(..., {}) にしない（GSA の消失と「まだ無い」を区別できなくなる）。
  service_account_annotations = module.platform_contract.platform.workload_identity.annotations["scalardb_analytics"]

  # values-test.yaml は AWS 専用の値（aws-s3 / RDS CA のマウント）で埋まっているため、
  # 環境別ファイルごと GCP 用に差し替える。templatefile() が掛かるので env_values_is_template = true。
  env_values_is_template = true
  env_values_override = {
    path = local.scalardb_analytics_env_values_path
    template_vars = {
      METERING_BUCKET = module.platform_contract.platform.object_storage.buckets["analytics_metering"].name
      # chart の appVersion ではなくこの値で image を決める（整合ガードの (3)(4)(5) が照合する）。
      ANALYTICS_SERVER_IMAGE_TAG = var.helm_charts.scalardb_analytics.image_tag
    }
  }

  # Dataproc からは infra 層が予約した内部 IP の内部 LoadBalancer で届く。IP は infra の出力を
  # 単一の出所にする（ここで組み立てない）。Local にしないと送信元がノード IP に化ける（Kong で実測）。
  external_service = {
    type                        = "LoadBalancer"
    load_balancer_ip            = data.terraform_remote_state.infra.outputs.scalardb_analytics_server.ip
    load_balancer_source_ranges = [module.platform_contract.platform.network.cluster_cidr]
    external_traffic_policy     = "Local"
    annotations                 = { "networking.gke.io/load-balancer-type" = "Internal" }
  }

  # メータリングは Workload Identity で書くのでキーが無い。app_db は使わないのに Pod の環境変数に入る。
  secret_keys = ["license", "catalog_db"]

  # Workload Identity のトークン取得先。Dataplane V2 ではこの宛先の許可が要る。
  metadata_server_egress = { cidr = "169.254.169.254/32", port = 80 }

  secret_store_name  = module.kubernetes_vault.secret_store_name
  secret_store_ready = var.helm_charts.external_secrets.enabled && var.helm_charts.vault.enabled

  depends_on = [
    module.kubernetes_kyverno,
    module.kubernetes_external_secrets,
    module.kubernetes_vault,
    terraform_data.scalardb_analytics_infra_kubernetes_parity_guard,
  ]
}

module "kubernetes_scalardb" {
  source     = "../../../../modules/kubernetes/scalardb"
  pod_labels = local.infra_pod_labels

  enabled       = local.chart_enabled.scalardb
  chart_version = var.helm_charts.scalardb.version
  environment   = var.environment # scalardb の helm_deploy 検査が環境名を見る（既定値に頼らない）
  db_type       = "postgresql-gcp"
  # Cloud SQL は PSC（Private Service Connect）経由のプライベート接続。
  # IP アドレスは platform 契約の platform_secrets.database_endpoints["app-db"]
  # （= module.network の PSC コンシューマ内部アドレス）から取得。
  app_db_address = module.platform_contract.platform_secrets.database_endpoints["app-db"]
  app_db_port    = module.platform_contract.platform.databases["app-db"].port
  # GCP は null。db_type が rds / mysql 以外だとモジュールが CA バンドルを取得しないため
  # （charts/scalardb/values-db-postgresql-gcp.yaml の注記どおり Cloud SQL は PSC 直結で不要）。
  # 明示的に渡すのは AWS 側と経路を揃え、platform 契約の値が実際に消費されるようにするため。
  rds_ca_bundle_url = module.platform_contract.platform.databases["app-db"].ca_bundle_url
  data_subnet_cidrs = module.platform_contract.platform.network.database_egress_cidrs
  service_cidr      = module.platform_contract.platform.network.service_cidr
  # GKE Dataplane V2 は service_cidr を見ないため control plane の CIDR も渡す。
  api_server_cidrs    = module.platform_contract.platform.network.api_server_cidrs
  vault_secret_prefix = var.environment
  # KSA に iam.gke.io/gcp-service-account を付与する。ScalarDB は JDBC（username/password）
  # で Cloud SQL に接続するため現時点では未使用だが、Cloud SQL Auth Proxy 導入時に必要になる。
  service_account_annotations = module.platform_contract.platform.workload_identity.annotations["scalardb"]
  # nodeSelector（node-role: app）は values-gcp.yaml で渡す（GKE 側モジュールが EKS と同名のラベルを付与する）。
  # GKE は Spot ノードに taint を付けないため values-gcp.yaml の gke-spot toleration は効いていない。
  extra_values_files = ["${path.module}/../../../../charts/scalardb/values-gcp.yaml"]

  secret_store_name  = module.kubernetes_vault.secret_store_name
  secret_store_ready = var.helm_charts.external_secrets.enabled && var.helm_charts.vault.enabled

  # ExternalSecret（external-secrets.io/v1）の CRD が必要なため ESO に依存させる。
  # ClusterSecretStore が無いと ExternalSecret の解決に失敗するため vault にも依存させる。
  depends_on = [module.kubernetes_kong, module.kubernetes_external_secrets, module.kubernetes_vault]
}

module "kubernetes_monitoring" {
  source     = "../../../../modules/kubernetes/monitoring"
  pod_labels = local.infra_pod_labels

  enabled                          = local.chart_enabled.monitoring
  alloy_chart_version              = var.helm_charts.monitoring.alloy_version
  node_exporter_chart_version      = var.helm_charts.monitoring.node_exporter_version
  kube_state_metrics_chart_version = var.helm_charts.monitoring.kube_state_metrics_version
  vault_secret_prefix              = var.environment
  cluster_name                     = module.platform_contract.platform.kubernetes.name
  cloud_provider                   = var.cloud

  # kube-prometheus-stack 未導入のため Namespace はこのモジュールで作る。
  # クラスタ内 Grafana も無いため SLO ダッシュボードは作成しない。
  create_namespace     = true
  enable_slo_dashboard = false

  # GKE は system-node-critical を scope 付き ResourceQuota のある Namespace でしか許可しない。
  # node-exporter と alloy がこの priorityClass を使うため GCP では必須（AWS は不要）。
  create_critical_priority_quota = true

  # Alloy は DaemonSet のため全ノードへの配置が必要（欠けると log 収集・Kong OTel 経路が不成立）。
  # GKE は Spot ノードに taint を付けないため values-gcp.yaml の gke-spot toleration は効いていない。
  extra_values_files = ["${path.module}/../../../../charts/monitoring/values-gcp.yaml"]

  # 送信先設定（空文字 = 無効。tfvars で環境ごとに切り替える）
  gitlab_otlp_endpoint        = var.helm_charts.monitoring.gitlab_otlp_endpoint
  loki_endpoint               = var.helm_charts.monitoring.loki_endpoint
  tempo_endpoint              = var.helm_charts.monitoring.tempo_endpoint
  prometheus_remote_write_url = var.helm_charts.monitoring.prometheus_remote_write_url
  traces_sampling_rate        = var.helm_charts.monitoring.traces_sampling_rate
  enable_kong_otel            = var.helm_charts.monitoring.enable_kong_otel

  # Kong のアクセスログを 90 日残す Cloud Logging のバケットへも送る。
  # infra 層の apply（platform の workload_identity の alloy と、infra の output の kong_access_log_id）が先。逆だと plan が Invalid index で落ちる。
  # バケット・Sink・_Default からの除外と Workload Identity は infra 層（kong-access-logs.tf）が作る。
  # ログ名は infra 層の Sink の filter と一致させるため、infra の output から読む。
  kong_access_log_archive = {
    cloud_logging = {
      project  = var.project_id
      log_name = data.terraform_remote_state.infra.outputs.kong_access_log_id
    }
  }
  service_account_annotations = module.platform_contract.platform.workload_identity.annotations["alloy"]

  secret_store_name  = module.kubernetes_vault.secret_store_name
  secret_store_ready = var.helm_charts.external_secrets.enabled && var.helm_charts.vault.enabled

  # ESO は導入済み（module.kubernetes_external_secrets）。ClusterSecretStore が無いと
  # ExternalSecret の解決に失敗するため vault にも依存させる。
  depends_on = [module.kubernetes_kyverno, module.kubernetes_kong, module.kubernetes_vault]
}

module "kubernetes_velero" {
  source     = "../../../../modules/kubernetes/velero"
  pod_labels = local.infra_pod_labels

  # try() で包まない。包むと tfvars の velero ブロックが消えた・キーを打ち間違えた場合に
  # enabled = false へ落ちて plan は緑のままバックアップだけ止まる。ttl も既定へ落ちると
  # infra 層の velero_backup_retention_days と食い違ったまま気づけない。
  # velero キーの存在は variables.tf の必須キー validation が保証する。
  enabled             = var.helm_charts.velero.enabled
  chart_version       = var.helm_charts.velero.version
  schedule            = var.helm_charts.velero.schedule
  ttl                 = var.helm_charts.velero.ttl
  csi_snapshot_driver = "pd.csi.storage.gke.io"
  kubeconfig_path     = terraform_data.kubeconfig.output

  object_storage = {
    backend = module.platform_contract.platform.object_storage.backend
    name    = module.platform_contract.platform.object_storage.buckets["velero"].name

    # WI 構成の velero-plugin-for-gcp は BackupStorageLocation の config.serviceAccount が
    # 無いと ObjectStore の初期化に失敗する。platform 契約に GCP 固有のキーを足さず、同じ GSA を指す
    # WI annotation から取る（直接インデックスなので、キーが消えたら plan が Invalid index で止まる）。
    config = merge(
      module.platform_contract.platform.object_storage.buckets["velero"].config,
      {
        service_account = module.platform_contract.platform.workload_identity.annotations["velero"]["iam.gke.io/gcp-service-account"]
      },
    )
  }

  service_account_annotations = module.platform_contract.platform.workload_identity.annotations["velero"]

  depends_on = [module.kubernetes_kyverno]
}

module "kubecost" {
  source = "../../../../modules/kubernetes/kubecost"

  enabled       = var.helm_charts.kubecost.enabled
  chart_version = var.helm_charts.kubecost.version
  cluster_id    = module.platform_contract.platform.kubernetes.name
  storage_class = module.platform_contract.platform.storage_class

  # 環境固有の値なので values-gcp.yaml に書かない。
  set_values = {
    "finopsagent.agent.kubecost.projectID" = var.project_id
  }

  service_account_annotations = {} # cloudCost を入れないため GSA 不要

  # 環境別が後勝ち。順序を逆にすると AWS で Spot 単価が黙って間違う。
  extra_values_files = [
    "${path.module}/../../../../charts/kubecost/values-gcp.yaml",
    "${path.module}/../../../../charts/kubecost/values-test.yaml",
  ]

  # Kong + Keycloak での公開。realm の client 部品 kong-kubecost の選択と同じ条件。
  # HTTPRoute の hostnames は書かない（Kyverno が namespace ラベルから注入する。keycloak と同じ）。
  kong_gateway = local.kubecost_exposed ? {
    subdomain     = local.app_subdomains.kubecost
    external_url  = local.kubecost_external_url
    allowed_cidrs = var.kubecost_allowed_cidrs
    # Kong → Keycloak は cluster 内 URL。トークンの iss は Keycloak の --hostname（外部 URL）になる。
    oidc_issuer          = "http://${module.kubernetes_keycloak.service_name}.${module.kubernetes_keycloak.namespace}.svc.cluster.local:80/realms/${local.keycloak_realm}"
    oidc_external_issuer = "${local.keycloak_external_url}/realms/${local.keycloak_realm}"
  } : null

  secret_store_name   = module.kubernetes_vault.secret_store_name
  secret_store_ready  = var.helm_charts.external_secrets.enabled && var.helm_charts.vault.enabled
  vault_secret_prefix = var.environment

  # kong_gateway を渡すと KongPlugin（KIC の CRD）・HTTPRoute（Gateway API の CRD）・ExternalSecret・Password
  # generator（ESO の CRD）を kubernetes_manifest で作る。更地 apply で plan が型を引けずに落ちないよう、CRD を入れる
  # module と、ClusterSecretStore の作成元・ESO への read policy に依存させる（keycloak-config-cli と同じ）。
  depends_on = [
    module.kubernetes_kyverno,
    module.gateway_api_crds,
    module.kubernetes_kong,
    module.kubernetes_external_secrets,
    module.kubernetes_vault,
    module.vault,
  ]
}

# 対象の namespace（VPA は対象と同じ namespace に置く）。キーは charts/vpa の targets[].namespace と同じ名前。
# 無効な add-on の namespace は無いので、module は有効な分だけに VPA を置く。
# 名前は module の namespace output から取り、参照するだけで作成順の依存が付く。
# 有効・無効は output ではなく enabled で決める（output は無効でも名前を返す）。
# ci-plan-rbac.tf の ci_plan_refresh_release_namespaces とは別物（あちらは Secret を読む namespace）。
locals {
  vpa_target_namespaces = {
    "kyverno"             = { chart = "kyverno", module_namespace = module.kubernetes_kyverno.namespace }
    "kong"                = { chart = "kong_operator", module_namespace = module.kubernetes_kong.namespace }
    "external-secrets"    = { chart = "external_secrets", module_namespace = module.kubernetes_external_secrets.namespace }
    "velero"              = { chart = "velero", module_namespace = module.kubernetes_velero.namespace }
    "snapshot-controller" = { chart = "velero", module_namespace = module.kubernetes_velero.snapshot_controller_namespace }
    "vault"               = { chart = "vault", module_namespace = module.kubernetes_vault.namespace }
    "auth"                = { chart = "keycloak", module_namespace = module.kubernetes_keycloak.namespace }
    "scalardb"            = { chart = "scalardb", module_namespace = module.kubernetes_scalardb.namespace }
    "monitoring"          = { chart = "monitoring", module_namespace = module.kubernetes_monitoring.namespace }
    "kubecost"            = { chart = "kubecost", module_namespace = module.kubecost.namespace }
  }
}

# VerticalPodAutoscaler の一覧。CRD は infra 層の enable_vertical_pod_autoscaling が入れる。
# infra 層を apply する前に helm_charts.vpa.enabled を true にすると module の precondition が plan で止める。
module "kubernetes_vpa" {
  source = "../../../../modules/kubernetes/vpa"

  enabled = var.helm_charts.vpa.enabled
  # infra 未 apply（output が無い）なら false に倒す。
  crd_installed = try(data.terraform_remote_state.infra.outputs.vertical_pod_autoscaling_enabled, false)
  namespaces = {
    for k, v in local.vpa_target_namespaces : k => { enabled = local.chart_enabled[v.chart], name = v.module_namespace }
  }

  extra_values_files = ["${path.module}/../../../../charts/vpa/values-gcp.yaml"]
}
