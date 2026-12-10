# ============================================================
# 共通変数
# ============================================================

variable "project_id" {
  description = "GCP プロジェクト ID"
  type        = string
}

variable "environment" {
  description = "環境名（test / staging）"
  type        = string

  validation {
    condition     = contains(["test", "staging"], var.environment)
    error_message = "environment は 'test' または 'staging' のみ指定できます。"
  }
}

variable "network" {
  description = "Runner VM を配置する VPC ネットワーク self_link"
  type        = string
}

variable "subnetwork" {
  description = "Runner VM を配置するサブネット self_link"
  type        = string
}

# ============================================================
# VM 設定変数
# ============================================================

variable "machine_type" {
  description = "GitLab Runner VM のマシンタイプ（例: e2-medium）。e2-medium は 2 vCPU / 4 GB。AWS t3.medium 相当。"
  type        = string
  default     = "e2-medium"
}

variable "zone" {
  description = "GitLab Runner VM を配置するゾーン（例: asia-northeast1-a）"
  type        = string
  default     = "asia-northeast1-a"
}

# ============================================================
# GitLab Runner 設定変数
# ============================================================

variable "gitlab_url" {
  description = "GitLab の URL"
  type        = string
  default     = "https://gitlab.com/"
}

variable "gitlab_runner_version" {
  description = "インストールする GitLab Runner のバージョン（例: 17.7.1）。固定して意図しない更新を防ぐ。"
  type        = string
}

variable "concurrent_jobs" {
  description = "同時実行ジョブ数"
  type        = number
  default     = 4
}

variable "runner_token_secret_id" {
  description = "Secret Manager に作成する GitLab Runner トークンのシークレット ID。空文字なら \"my-infra-<environment>-gitlab-runner-token\" を導出する。トークンは構築スクリプト（setup-gcp-test.sh bootstrap-runner-token）が本 apply の前に登録する。既存の VM に後から入れたときは VM の停止・起動で反映する。"
  type        = string
  default     = ""
  # null を渡されても default の空文字に倒す。呼び出し側が optional(string) で受けると
  # null が来て、null != "" が真になり secret_id が null のまま導出も重複検査も効かない。
  nullable = false
}

# 同じ VM に複数プロジェクト分の Runner を相乗りさせる場合、gitlab-runner register を
# 複数回実行することになる（config.toml に [[runners]] が複数並ぶ）。その2本目以降の
# トークンを置く Secret をここに列挙する。AWS 版の extra_ssm_parameter_names と同じ役割。
variable "extra_runner_token_secret_ids" {
  description = "runner_token_secret_id 以外に、この VM で登録する Runner トークンの Secret ID 一覧。Secret コンテナは本モジュールが作成し、バージョン（実トークン）は構築スクリプト（setup-gcp-test.sh bootstrap-runner-token）が、環境ルートの gitlab_runner.extra_runners に従って GitLab API で Runner を作って登録する。"
  type        = list(string)
  default     = []

  # primary と同じ ID を書くと同名 Secret を二重に作りに行き、apply が AlreadyExists で
  # 落ちる。原因がエラーからは読み取りにくいため plan の前に弾く。比較相手は var では
  # なく導出後の local。var のままだと既定の空文字と比べることになり検査が死ぬ。
  validation {
    condition     = !contains(var.extra_runner_token_secret_ids, local.runner_token_secret_id)
    error_message = "extra_runner_token_secret_ids に primary と同じ Secret ID (${local.runner_token_secret_id}) は指定できない。primary は自動で登録される。"
  }
}

variable "resource_policies" {
  description = "Runner VM に付けるリソースポリシーの self_link（インスタンススケジュール）。GCE の制約で 1 個まで。"
  type        = list(string)
  default     = []

  validation {
    condition     = length(var.resource_policies) <= 1
    error_message = "resource_policies は 1 個まで（GCE は VM 1 台につきインスタンススケジュール 1 個）。"
  }
}

variable "instance_creator_members" {
  description = "Runner VM を作成するプリンシパルのリスト（例: [\"serviceAccount:ci-apply@project.iam.gserviceaccount.com\"]）。Runner VM SA への roles/iam.serviceAccountUser（actAs）を付与する。CI apply SA 等、VM 作成権限が必要なプリンシパルを渡すこと。"
  type        = list(string)
  default     = []
}
