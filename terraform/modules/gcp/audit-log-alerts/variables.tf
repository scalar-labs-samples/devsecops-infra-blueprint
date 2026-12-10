variable "project_id" {
  description = "GCP プロジェクト ID。監査ログを読むプロジェクトと、アラートを置くプロジェクトは同じ。"
  type        = string
}

variable "environment" {
  description = "環境名。通知メッセージの先頭（[GCP/<environment>]）とリソース名に入れる。AWS と同じ Slack チャンネルに届くので、どのクラウドのどの環境かをここで示す。"
  type        = string

  validation {
    condition     = contains(["test", "staging"], var.environment)
    error_message = "environment は 'test' または 'staging' を指定してください。production は全モジュールの validation を一括で開ける作業（実装計画 X-2）で対応します。"
  }
}

variable "enable_alerts" {
  description = <<-EOT
    通知チャネルとログベースアラートを作るか。false なら、トークンを入れる Secret の入れ物と、token_reader_members への読み取りの付与だけを作る。

    true の apply は Secret の版を ephemeral で読むので、版が無いと失敗して apply が止まる（Secret の入れ物が
    同じ apply で作られると、値を登録する時間が無い）。版を先に入れる経路は 2 つ。
    (1) false で apply して入れ物を作り、版 1 を手で登録してから true にする。
    (2) 入れ物だけを -target で先に作り、版を登録してから true で apply する（GCP test は
        setup-gcp-test.sh の bootstrap-alert-token → apply-infra がこれ）。
  EOT
  type        = bool
}

variable "slack_channel_name" {
  description = "通知先の Slack チャンネル（例: #alerts-staging）。ボットをこのチャンネルに入れておくこと（入れないと not_in_channel で届かない）。"
  type        = string

  validation {
    condition     = can(regex("^#[a-z0-9_-]{1,80}$", var.slack_channel_name))
    error_message = "slack_channel_name は # で始まるチャンネル名で指定してください（例: #alerts-staging）。"
  }
}

variable "slack_token_secret_version" {
  description = <<-EOT
    Slack の Bot User OAuth Token（chat:write）を入れた Secret Manager の版の番号。

    トークンの値は Terraform に渡さない。このモジュールが作る Secret（secret_id は output の
    slack_token_secret_id）に、値を手で登録する（gcloud secrets versions add）。登録して返った版の番号を
    ここに書く。モジュールはその版を ephemeral で読み、auth_token_wo で通知チャネルに渡す
    ので、state にも plan にも値は残らない。

    トークンを差し替えるときは、Secret Manager に新しい版を登録した後、この番号を上げて apply する。
    write-only 属性は値が変わっても差分に出ないので、番号を上げないと通知チャネルに反映されず、
    通知が黙って止まる。この番号は auth_token_wo_version にも使うので、上げれば必ず書き直される。

    true の apply より前に、この番号の版を登録しておくこと（無いと ephemeral の読み取りが失敗する）。
  EOT
  type        = number

  validation {
    condition     = var.slack_token_secret_version >= 1 && floor(var.slack_token_secret_version) == var.slack_token_secret_version
    error_message = "slack_token_secret_version は 1 以上の整数で指定してください（Secret Manager の版の番号）。"
  }
}

variable "notification_rate_limit_seconds" {
  description = "同じアラートポリシーの通知の最小間隔（秒）。ログ一致型のアラートは必須の設定で、最小は 300。この間に起きた同じ種類の操作は、最初の 1 件の通知にまとまる。"
  type        = number
  default     = 300

  validation {
    condition     = var.notification_rate_limit_seconds >= 300
    error_message = "notification_rate_limit_seconds は 300 以上にしてください（ログ一致型アラートの最小値）。"
  }
}

variable "auto_close_seconds" {
  description = "インシデントを自動で閉じるまでの秒数（1800 〜 604800）。"
  type        = number
  default     = 1800

  validation {
    condition     = var.auto_close_seconds >= 1800 && var.auto_close_seconds <= 604800
    error_message = "auto_close_seconds は 1800 以上 604800 以下にしてください。"
  }
}

variable "read_token" {
  description = <<-EOT
    Secret Manager のトークンを読んで通知チャネルに渡すか。false なら読まず、保存されない目印の値（plan-only-not-a-token）を渡す。

    MR の plan（全ブランチから使える plan 用 SA）には Secret を読ませない（global/gcp/main.tf の ci_plan_refresh の
    コメント「全ブランチから impersonate できる ci_plan には持たせない」と同じ方針。Vault の plan role を main の plan_refresh にだけ
    束ねている前例にも揃える）。MR の plan のジョブは false、main の plan（main 限定の plan(refresh) SA。token_reader_members で
    この Secret だけ読める）・apply・手元は true（root の変数の既定）。write-only の値は state に残らず差分にも出ないので、false で plan しても
    通知チャネルに余計な差分は出ない（版 auth_token_wo_version を上げたときだけ更新として出る）。
    false の plan は、トークンの読み取りが通ることまでは確かめない（main の plan・apply・手元で確かめる）。
    ⚠️ false で apply してはいけない（作成時に目印が送られ、通知が届かなくなる）。MR の plan のジョブと、setup-gcp-test.sh の apply-infra が取る保存しない確認用の plan（plan 用ロールの確認）以外では渡さない。
  EOT
  # 既定を置かない（呼び出す root が必ず渡す）。モジュールの既定に頼ると、既定を変える編集で
  # apply が目印を送っても、apply のジョブの確認（環境変数・TF_CLI_ARGS・tfvars を見る）には映らない。
  type = bool
}

variable "token_reader_members" {
  description = <<-EOT
    トークンの Secret 1 本だけに roles/secretmanager.secretAccessor を与えるメンバー（"serviceAccount:..." の形）。

    main の plan で ephemeral の読み取りを通すため、main からしか impersonate できない plan(refresh) SA を渡す。
    こうすると、読み取りが壊れていること（版が無い・権限が無い）が、apply を押す前に main の plan の赤で分かる
    （main の plan が緑なら、apply の plan もこの読み取りで落ちない）。壊れている間はその root の apply が
    play できない（apply は main の plan を needs に持つ）ことは変わらないので、直すのは forward-fix の MR。
    全ブランチから使える plan 用 SA は渡さない（ブランチを push できる人が Bot トークンを持ち出せる）。
    enable_alerts に関係なく作る（enable_alerts = true の MR がマージされた時点で読めるように）。
    apply 用 SA も渡す（以前の作業で roles/secretmanager.admin を外したため、この付与が無いと apply の ephemeral の読み取りが 403 になる）。
  EOT
  type        = list(string)
  default     = []

  validation {
    condition     = alltrue([for m in var.token_reader_members : can(regex("^serviceAccount:[^@\\s]+@[^@\\s]+$", m))])
    error_message = "token_reader_members は \"serviceAccount:<メールアドレス>\" の形で指定してください（plan(refresh) SA を想定）。"
  }
}

variable "failure_email" {
  description = <<-EOT
    通知の送信失敗を知らせるメールアドレス。空なら送信失敗のアラートを作らない。
    group は使えない場合がある: メールの送信元（alerting-noreply@google.com）は組織の外で、group の「投稿できるユーザー」が
    組織全体までしか選べない（外部からの投稿を管理者が許していない）と、受け付けられず届かない（GCP test で実測。同じ通知が個人の
    アドレスには届いた）。外部から受けられるアドレスを指定する。宛先が 1 人だと、その人が見られない間は気づけない。

    Slack のトークンの失効・ボットのチャンネルからの退出で通知が黙って止まっても、気づけるようにする。
    対象はプロジェクト内のすべての通知チャネル（このモジュールの Slack に限らない）の送信失敗。
    Cloud Monitoring は通知の送信失敗を notification_channel_events のログに ERROR で残す。この失敗は
    Slack では知らせられない（Slack が壊れている）ので、別の経路のメールで知らせる。
    enable_alerts = true のときだけ作る。
  EOT
  type        = string
  default     = ""

  validation {
    condition     = var.failure_email == "" || can(regex("^[^@\\s]+@[^@\\s]+\\.[^@\\s]+$", var.failure_email))
    error_message = "failure_email はメールアドレスの形で指定してください（空なら送信失敗のアラートを作らない）。"
  }
}
