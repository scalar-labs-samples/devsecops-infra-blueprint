# このファイルの置き場所が state 名の出どころ。
# state 名は `global-gcp-<このファイル名>` になる: envs/test.tfvars → global-gcp-test。
# 境界が増えたら（2つ目の GCP project ができたら）このファイルをもう1本足す。
# 中身をコピーするときは terraform_operators / terraform_appliers を無検討で写さないこと
# （個人アカウントのまま増やさない）。
#
# environments 側と同じく tfvars で固定する。GCP は project が環境境界であり、
# CI 変数に出すと GCP_ENVIRONMENT を切り替えても追随しない。
project_id = "my-infra-test"
region     = "asia-northeast1"

gitlab_project_path = "your-group/your-project"

# 人間向け IAM。対象は project_id のみ。この root は CI から apply しない。
# roles/owner は iam.serviceAccounts.getAccessToken を含まないため、owner を持っていても
# SA の impersonate はできない。ローカル apply を CI と同じ ID で流す構築者は下 2 つに入れる。

project_viewers = [] # roles/viewer。閲覧のみ

# 構築者。infra / kubernetes をローカルから CI と同じ ID で流すために必要。
# bootstrap フェーズ（構築者1名）のため plan/apply とも同一。
# 複数人が加わる際は apply のみに絞ること（variables.tf の description 参照）。
terraform_operators = ["user:admin@example.com"] # plan SA を impersonate。tfstate を読める
terraform_appliers  = ["user:admin@example.com"] # apply SA を impersonate。実質何でもできる
