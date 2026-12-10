variable "cloud" {
  description = "このルートが対象とするクラウド。infra state の platform.cloud_provider と照合し、tf_state_address の配線ミスを plan で検出する。"
  type        = string

  validation {
    condition     = contains(["aws", "azure", "gcp"], var.cloud)
    error_message = "cloud は 'aws' / 'azure' / 'gcp' のいずれかを指定してください。"
  }
}

variable "environment" {
  description = "環境名"
  type        = string

  validation {
    condition     = contains(["test", "staging"], var.environment)
    error_message = "environment は 'test' または 'staging' のみ指定できます。"
  }
}

variable "project_id" {
  description = "GCP プロジェクト ID"
  type        = string

  validation {
    condition     = can(regex("^[a-z][a-z0-9-]{4,28}[a-z0-9]$", var.project_id))
    error_message = "project_id は GCP のプロジェクト ID 形式（英小文字始まり、英小文字・数字・ハイフンで 6〜30 文字、末尾はハイフン不可）で指定してください。"
  }
}

variable "region" {
  description = "GCP リージョン"
  type        = string
}

variable "vault_address" {
  description = "Vault provider のアドレス。GCP の Vault は ClusterIP のため、手元・CI とも kubectl port-forward の上で既定値のまま使う。CI も TF_VAR_vault_address として明示的に渡すが、値は既定と同じになる。"
  type        = string
  default     = "http://localhost:8200"
}

variable "helm_charts" {
  description = "Helm chart installation settings. Use enabled to toggle ON/OFF and version to pin the chart version."
  # type = any を使用している理由:
  # root module は主にこの値を各 modules/kubernetes/* サブモジュールに渡す（enabled や一部の属性・下の validation は root でも読む）。
  # 型の検証は各サブモジュールの variables.tf（enabled: bool, chart_version: string）が担う。
  # root module で同じ型定義を二重管理すると Helm chart 追加のたびに両方修正が必要になるため type = any を採用。
  type = any
  validation {
    condition = alltrue([
      for key in ["kong_operator", "monitoring", "external_secrets", "kyverno", "scalardb", "scalardb_analytics", "vault", "keycloak", "velero", "kubecost", "vpa"] :
      contains(keys(var.helm_charts), key)
    ])
    # GCP test は接続可能なものから順に追加していくため必須キーは現在導入済みモジュール、
    # および先行して tfvars を用意しているモジュールを含む。
    # モジュール追加のたびにここにキーを追加すること。
    error_message = "helm_charts に必須キー (kong_operator, monitoring, external_secrets, kyverno, scalardb, scalardb_analytics, vault, keycloak, velero, kubecost, vpa) が不足しています。"
  }
  # 空にすると chart が appVersion に戻り、版の照合を黙ってすり抜ける。
  validation {
    condition     = can(regex("^[0-9]+\\.[0-9]+\\.[0-9]+$", var.helm_charts.scalardb_analytics.image_tag))
    error_message = "helm_charts.scalardb_analytics.image_tag に Analytics Server のタグ（例: 3.19.0）を書いてください。chart の appVersion には任せません。"
  }

  # karpenter_*_namespaces は廃止した（対象は namespace のラベル example.io/node-pool で決める）。
  # type = any のため、古い tfvars に残っていても黙って無視され、ラベルの無い namespace には何も効かない。plan で止める。
  validation {
    condition = !anytrue([
      for k in ["karpenter_app_namespaces", "karpenter_scalar_namespaces"] : can(var.helm_charts.kyverno[k])
    ])
    error_message = "helm_charts.kyverno.karpenter_*_namespaces は廃止した。対象の namespace には、ラベル example.io/node-pool（app または scalar）を付けること（各 module の node_pool、または Argo CD の managedNamespaceMetadata）。"
  }
}

variable "gateway_api_crds_version" {
  description = "Kubernetes Gateway API（standard channel）CRD のバージョン。Helm chart 経由ではなく直接管理するため helm_charts とは別管理にしている。"
  type        = string

  validation {
    condition     = can(regex("^[0-9]+\\.[0-9]+\\.[0-9]+$", var.gateway_api_crds_version))
    error_message = "gateway_api_crds_version は X.Y.Z 形式で指定してください。例: 1.2.1"
  }
}

variable "tf_state_address" {
  description = "infra root の GitLab Terraform HTTP backend アドレス。CI では TF_VAR_tf_state_address を設定すること。ローカル apply 時は個人アクセストークンで直接指定する。"
  type        = string
}

variable "tf_state_password" {
  # 渡した値は terraform_remote_state の config として state に残る。CI はジョブ終了で失効する
  # CI_JOB_TOKEN を渡す。手元では渡さない（空なら TF_HTTP_PASSWORD を使う。main.tf 参照）。
  description = "infra state を読む GitLab のトークン。CI では CI_JOB_TOKEN を渡す。手元の apply では渡さず、TF_HTTP_PASSWORD（backend と同じ PAT）を使わせる。"
  type        = string
  default     = ""
  nullable    = false
  sensitive   = true
}

variable "vault_version_override" {
  # Vault に認証できない plan（MR 側の terraform_gcp_k8s_plan）を通すために要る。
  # provider は vault_kubernetes_auth_backend_config の CustomizeDiff で
  # GetVaultVersion().GreaterThanOrEqual(1.9.3) を呼ぶが、この関数は版を取れないと
  # error ではなく nil を返すため、provider が nil pointer で panic して plan ごと死ぬ
  # （4.8.0 / 最新の 5.11.0 とも同じコード）。CustomizeDiff の本体は state にある
  # ときだけ走るので、module.vault を apply した瞬間から落ちるようになる。
  # 版の取得は token 必須の経路（setClient → LookupSelf）なので、Vault に到達できても
  # 認証しないジョブは救われない。skip_get_vault_version も nil のままなので効かない。
  # 空文字なら provider に渡さず、従来どおり Vault から版を取る。CI は認証しない plan ジョブ
  # でだけ、この root の terraform.tfvars の allowed_images にあるタグから導出して渡す。
  description = "Vault provider が使うサーバー版を固定する。Vault に認証しない plan ジョブ用（空文字なら Vault から取得）。実際に動いている Vault の版と揃えること。"
  type        = string
  default     = ""
  nullable    = false

  validation {
    condition     = var.vault_version_override == "" || can(regex("^[0-9]+\\.[0-9]+\\.[0-9]+$", var.vault_version_override))
    error_message = "vault_version_override は \"\"（Vault から取得）か X.Y.Z 形式で指定してください。例: 1.21.2"
  }
}

variable "vault_bootstrap_token" {
  description = "初回 bootstrap 時のみ使用する Vault root token。設定されている場合は GCP Auth Method を無効化して token 認証にフォールバックする。通常運用時は空文字のままにすること。"
  type        = string
  default     = ""
  sensitive   = true
}

variable "vault_login_jwt" {
  # 空のままだと auth_login_gcp を生成しない（bootstrap token 常用にフォールバックさせない）。
  # nullable = false は「空文字センチネル」に null がすり抜けるのを防ぐ。null は != "" が
  # 真になるため、既定に倒れず null のまま auth_login_gcp が生成される。
  description = "Vault の GCP auth method 用の署名済み JWT。scripts/setup-gcp-test/vault-login-jwt.sh が発行する。"
  type        = string
  default     = ""
  nullable    = false
  sensitive   = true
}

variable "keycloak_config_cli_image" {
  description = "adorsys/keycloak-config-cli の完全なイメージ参照（タグ+digest）。Helm chart ではなく自前の Kubernetes Job で実行するため helm_charts とは別管理にしている"
  type        = string
}

variable "vault_login_role" {
  # plan(refresh)（read-only）と apply（write）で別 role を使うため、providers.tf の
  # auth_login_gcp.role を呼び出し側から選べるようにする。
  # 空文字は「Vault に接続しない」の意味で、apply 用 write role へは倒さない
  # （providers.tf の for_each 条件を参照）。nullable = false は null が空文字判定を
  # すり抜けるのを防ぐため。
  description = "Vault の GCP auth method で使う role 名。vault-login-jwt.sh の plan_refresh/apply モードと対応させ、同じ role 名を渡すこと（aud=https://vault/<role> と食い違うと login が拒否される）。空文字なら auth_login_gcp を生成しない。"
  type        = string
  default     = ""
  nullable    = false

  # role 名を取り違えても Vault が bound_service_accounts と aud の両方で弾くため実害は
  # login の失敗に留まるが、原因が CI ジョブのログからしか分からない。この root が渡しうる
  # 2つの role に限定して、typo を plan の手前で落とす。
  validation {
    condition = contains(
      ["", "gitlab-ci-${var.environment}", "gitlab-ci-plan-${var.environment}"],
      var.vault_login_role
    )
    error_message = "vault_login_role は \"\"（Vault に接続しない） / gitlab-ci-${var.environment} / gitlab-ci-plan-${var.environment} のいずれかを指定してください。"
  }
}

variable "kong_wildcard_record_enabled" {
  description = "base_domain 設定時にワイルドカード A レコード（Kong の L4 LB 宛て）を作るか。Kong 未適用の初回構築と、Kong を消している間だけ false で apply する（README）。CAA はこの値に関係なく作る。"
  type        = bool
  default     = true
  nullable    = false
}

variable "kubecost_allowed_cidrs" {
  description = "kubecost UI（Kong 越し）を開いてよい送信元 CIDR（ip-restriction の allow）。社内の出口 IP で、infra の master_authorized_networks の office を写している（IP が変わったら両方直す）。送信元 IP は kubernetes/test/kong の externalTrafficPolicy: Local で保存される。公開しない環境でも値は要る（空にできない）。形式の検査は modules/kubernetes/kubecost が行う。"
  type        = list(string)
}

variable "vault_consumers_enabled" {
  description = "Vault の KV と Cloud SQL のロールを前提にする Helm release（main.tf の local.vault_consumer_charts。keycloak は keycloak-config-cli を含む）を作るか。更地からの初回構築で、Vault を初期化して KV とロールを入れる前の apply だけ false にする（README）。既存環境で false にするとこれらの release を削除する。"
  type        = bool
  default     = true
  nullable    = false

  # false が要るのは root token で流す初回の apply だけ。CI の apply は必ず vault_login_jwt を渡す
  # （.gcp_terraform_k8s_vault_base）ので、共有の CI 変数に root token が入っていても jwt で閉じる。
  validation {
    condition     = var.vault_consumers_enabled || (var.vault_bootstrap_token != "" && var.vault_login_jwt == "")
    error_message = "vault_consumers_enabled = false は vault_bootstrap_token（root token）を渡し vault_login_jwt を渡さない初回構築の apply でだけ使えます。CI の apply・既存環境では渡さないでください（Vault を前提にする release を削除します）。"
  }
}
