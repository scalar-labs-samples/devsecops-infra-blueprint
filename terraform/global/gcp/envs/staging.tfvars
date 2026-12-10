# このファイルの置き場所が state 名の出どころ。
# state 名は `global-gcp-<このファイル名>` になる: envs/staging.tfvars → global-gcp-staging。
# 中身は test.tfvars からの写しではなく、staging の project 向けに決め直した値。
# 追加の際に写してはいけない項目は test.tfvars の先頭コメントを参照（terraform_operators /
# terraform_appliers を無検討で写さない）。
#
# environments 側と同じく tfvars で固定する。GCP は project が環境境界であり、
# CI 変数に出すと GCP_ENVIRONMENT を切り替えても追随しない。
project_id = "my-infra-staging"
region     = "asia-northeast1"

gitlab_project_path = "your-group/your-project"

# 人間向け IAM。対象は project_id のみ。この root は CI から apply しない。
# roles/owner は iam.serviceAccounts.getAccessToken を含まないため、owner を持っていても
# SA の impersonate はできない。ローカル apply を CI と同じ ID で流す構築者は下 2 つに入れる。

project_viewers = [] # roles/viewer。閲覧のみ

# 構築者。infra / kubernetes をローカルから CI と同じ ID で流すために必要
# （Vault の bootstrap は手元から apply する）。
# 個人アカウントではなく group で渡す。メンバーの増減は Google Workspace 側で行い、
# Terraform の差分にはしない。
#
# 2 つの group は用途が違うので混ぜないこと。
# - my-infra-operators: IAP 踏み台へアクセスするための group で、test の iap_members も同じ
#   （terraform/environments/gcp/test/infra/terraform.tfvars）。踏み台に入れたいだけの人も入る。
#   ここでは plan SA（tfstate を読める）の impersonate にだけ使う。
# - my-infra-terraform-appliers: apply SA の impersonate 専用。apply SA は
#   roles/resourcemanager.projectIamAdmin を含み実質何でもできるため、踏み台の
#   アクセス権と同じ group で増減させないよう、operators とは別に持つ。
#   オーナーは構築者 1 名、参加は招待制、外部メンバーは禁止にすること。この group の管理権限が
#   そのまま apply 権限の入口になる。
terraform_operators = ["group:infra-operators@example.com"]          # plan SA を impersonate。tfstate を読める
terraform_appliers  = ["group:infra-terraform-appliers@example.com"] # apply SA を impersonate。実質何でもできる
