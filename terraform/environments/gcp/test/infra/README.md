# GCP Test 環境 — インフラ（Terraform）

GCP Test 環境のインフラを Terraform で管理するルートモジュールです。

## 統合済みモジュール

| モジュール | 用途 |
|---|---|
| `modules/gcp/network` | VPC・サブネット・Cloud NAT・IAP |
| `modules/gcp/kms` | Cloud KMS キーリング・暗号鍵 |
| `modules/gcp/storage` | GCS バケット（Velero 等） |
| `modules/gcp/database` | Cloud SQL（PSC 接続・CMEK） |
| `modules/gcp/kubernetes-cluster` | GKE クラスター・ノードプール・Workload Identity |
| `modules/gcp/gitlab-runner` | GitLab CI セルフホスト Runner VM |
| `modules/gcp/dataproc` | Dataproc クラスター（ScalarDB Analytics の Spark 実行基盤）・ログ/一時 GCS バケット。**test 環境では `enabled = false`**（`idle_delete_ttl` で1時間後に GCP が自動削除し、plan が毎回再作成を出すため）。Spark の実行確認が必要なときだけ true にする |

## 構成ファイル

| ファイル | 用途 |
|---|---|
| `backend.tf` | GitLab HTTP バックエンド設定 |
| `versions.tf` | Terraform / プロバイダーバージョン固定 |
| `providers.tf` | Google プロバイダー設定 |
| `variables.tf` | 入力変数定義 |
| `main.tf` | モジュール呼び出し |
| `instance_schedule.tf` | Runner VM・踏み台 VM の夜間停止（インスタンススケジュール） |
| `dns.tf` | `base_domain` の権威ゾーン（Cloud DNS） |
| `scalardb-analytics.tf` | ScalarDB Analytics Server の内部 LoadBalancer 用の IP 予約（`scalardb_analytics_enabled`） |
| `outputs.tf` | 出力値（他モジュール連携用） |
| `terraform.tfvars` | 環境固有の実値 |

## 認証情報の注入

CI（GitLab CI）は Workload Identity Federation で認証する。**SA キー（JSON）は発行しない。**
`.gitlab-ci.yml` の `.gcp_terraform_base` が OIDC トークンから `external_account` 形式の
credential ファイルをジョブ内で生成し、`after_script` で削除する。

プロジェクトの CI/CD 変数に登録するのは次の4つ（いずれも Masked。**Protected は付けない**。
apply / refresh の main 限定は変数の Protected ではなく GCP 側 WIF の `attribute.sub` が担保するため、
Protected を付けると MR ブランチで変数が渡らず plan だけが落ちる）。
Environment scope は環境ごとに `gcp-<環境>-*`（test は `gcp-test-*`）にする。`*` で登録すると
別環境のジョブにも同じ値が届く。登録・削除の後は `scripts/verify-gcp-ci-variable-scope.sh`
（staging も入れたら `scripts/verify-gcp-ci-variable-scope.sh test staging`）で、`*` が残っていないことと
各環境の値がそろっていることを確かめる（読み取りだけ。値は出さない）。4本はプロジェクト変数だけで持ち、
親 group には登録しない（group の `*` は `environment:` の無いジョブに届く）。スクリプトは親 group も確かめるが、
group の変数は group の Owner でないと読めないので、読めない group は WARN で「未確認」と出して判定から外す。
group 側に4本が無いことは、その group の Owner に Settings > CI/CD > Variables で見てもらって確かめる。

| 変数 | 値 | 取得元 |
|---|---|---|
| `GOOGLE_WORKLOAD_IDENTITY_PROVIDER` | WIF Provider のリソース名 | `terraform/global/gcp` の `workload_identity_provider_name` output |
| `GOOGLE_PLAN_SERVICE_ACCOUNT` | MR の plan で impersonate する read-only SA | `ci_plan_service_account_email` output |
| `GOOGLE_PLAN_REFRESH_SERVICE_ACCOUNT` | main の plan（refresh あり）で impersonate する read-only SA | `ci_plan_refresh_service_account_email` output |
| `GOOGLE_APPLY_SERVICE_ACCOUNT` | apply で impersonate する write SA | `ci_apply_service_account_email` output |

`.gitlab-ci.yml` は `GCP_SERVICE_ACCOUNT` を上記のいずれかに切り替える
（`.gcp_terraform_base` の既定は最も弱い plan 用で、apply ジョブと main の plan ジョブが
`variables:` で上書きする。

**`GCP_SERVICE_ACCOUNT` はこの 4 つに含めない。** CI/CD 変数（プロジェクト変数）も
Run pipeline / schedule / trigger のパイプライン変数も、GitLab の優先順位ではジョブの
`variables:` より上にある。外から渡すと 3 つの SA が同じものに潰れ、権限分離が黙って消える。

plan 用の SA が 2 つに分かれているのは権限の範囲が違うため。`ci_plan_refresh` だけが
kubernetes レイヤーの helm リリース Secret を読む RBAC を持ち、その WIF は apply と同じく
main 限定になっている。`ci_plan`（全ブランチから impersonate 可）には Kubernetes RBAC を
与えないこと。詳細は
[`../kubernetes/ci-plan-rbac.tf`](../kubernetes/ci-plan-rbac.tf) の冒頭コメント。

ローカル実行時は Application Default Credentials を使用する。

```bash
gcloud auth application-default login
```

## プロジェクト識別子と CI SA の扱い

`project_id` は `terraform.tfvars` に置く。CI 変数には出さない。

GCP は project が環境境界であり、`project_id` は環境ごとに変わる。WIF の CI 変数4本は
environment scope（`gcp-test-*` / `gcp-staging-*`）で環境ごとに分け、これを読む8本のジョブは
`environment:` を宣言する（`scripts/check-ci-plan-needs.sh` が宣言漏れを検査する）。
`*` の単一値だと `GCP_ENVIRONMENT` を切り替えても追随せず、別環境の構成を test プロジェクトへ
適用してしまう。

クラウド識別子の渡し方は3クラウドで3様になる。これは移植の漏れではなく、各 provider の
認証モデルの違いによる。

| クラウド | 識別子 | 渡し方 | 理由 |
|---|---|---|---|
| AWS | account ID | 渡さない | assume したロールの STS 資格情報から `data.aws_caller_identity` で導出できる（`environments/aws/test/kubernetes/ci-deploy.tf`） |
| Azure | subscription ID | `ARM_SUBSCRIPTION_ID` 環境変数 | azurerm provider が環境変数から受け取るため tfvars に持たない |
| GCP | project ID | `terraform.tfvars` | google provider が project の明示指定を要求し、かつ project が環境境界そのものになる |

CI apply SA のメールアドレスは変数で受けず、`main.tf` の `local.ci_apply_sa_email` で
`project_id` から導出する。

```hcl
ci_apply_sa_email = "infra-terraform-apply@${var.project_id}.iam.gserviceaccount.com"
```

SA 名は `terraform/global/gcp` が `account_id = "infra-terraform-apply"` で固定しており、SA は
`project_id` のプロジェクト内に作られるため、独立した入力を持つ必要がない。変数で受けると
`project_id` と食い違ったときに、別環境の SA へ `actAs` を渡す経路ができる。

plan(refresh) SA も同じ形で `local.ci_plan_refresh_sa_email` に持つ。Vault の GCP auth method
（`modules/vault` から切り出した `module.gcp_vault_auth`）が
`bound_service_accounts` に plan(refresh) / apply / 踏み台の3本を要求するため。この3本は
`outputs.tf` から出しており、`kubernetes` root の Vault auth は remote state 経由で読む。
ただし `kubernetes/ci-plan-rbac.tf` の `local.ci_plan_refresh_sa_email`（RBAC の subject）だけは
命名規則の写しを持つ。

全ブランチから impersonate できる `ci_plan` は Vault の `bound_service_accounts`
から外し、main 限定の `ci_plan_refresh` を bind している（`modules/vault` 側も
write policy（`gitlab_ci`）と read-only policy（`gitlab_ci_plan`）に分離済み）。`ci_plan` 自体は
`.gcp_terraform_base` の既定 SA として引き続き使うため、`local.ci_plan_sa_email` /
`output.ci_plan_sa_email` は消さずに残している（`assert_ci_sa_identity_matches` の照合対象。
下記参照）。

同じ導出は `scripts/setup-gcp-test/lib/config.sh`（`CI_PLAN_SA` / `CI_PLAN_REFRESH_SA` /
`CI_APPLY_SA`）と `kubernetes/ci-plan-rbac.tf`（`ci_plan_refresh_sa_email`）も独立に持つ。
`global/gcp` 側で `account_id` を変えるときは、この root の `main.tf`・`config.sh`・`ci-plan-rbac.tf` の3箇所を同時に直すこと。
`main.tf`（`local.ci_plan_sa_email` / `local.ci_plan_refresh_sa_email` / `local.ci_apply_sa_email`）と
`config.sh` の食い違いは、`setup-gcp-test.sh` の `assert_ci_sa_identity_matches` がどのステップでも
GCP を叩く前に検出する。`ci-plan-rbac.tf` の `ci_plan_refresh_sa_email` はこの照合の対象外（SA の実在は同ファイルの
`data "google_service_account" "ci_plan_refresh"` が plan で確かめる）。

`project_id` も同じ形で3箇所にある（環境 root と `global/gcp` の `envs/<env>.tfvars`、`config.sh` の
`GCP_PROJECT_ID`）。同じ照合がこの軸も突き合わせるため、`GCP_PROJECT_ID` を環境変数で上書きして
別プロジェクトの SA を impersonate しながら tfvars の project へ apply する、という経路も塞がれる。

`project_id` は SA のメールアドレスを組み立てる材料でもあるため、`variables.tf` の `validation` で
GCP のプロジェクト ID 形式を検査している。`terraform validate` は変数の値を見ないので、
この検査が働くのは `plan` 以降になる。

導出先の SA が実在するかは `data "google_service_account" "ci_apply"` が plan で確かめる。
上の照合は文字列どうしの突き合わせなので、「名前は正しいが SA がまだ無い」は捕まらない。
この data は `instance_creator_members` からは参照していないが、参照の有無に関わらず plan で
読まれるため存在確認としては同じに効く（`for_each` のキーを静的に保つためあえて参照していない）。

### 環境を増やすときの前提

この導出は「`var.project_id` のプロジェクトに `infra-terraform-apply` が実在すること」に依存する。
環境ごとに対象 project へ `terraform/global/gcp` を1本ずつ apply すればこの前提は成り立つ。

`terraform/global/gcp` は state と tfvars を環境ごとに分けてある。

- `terraform/global/gcp/envs/<env>.tfvars` が環境ごとに `project_id` を持つ。
  `terraform.tfvars` は置かない（自動ロードされるため、`-var-file` の付け忘れが
  黙って test の値を使う経路になる）
- state 名は `scripts/setup-gcp-test/lib/config.sh` の `TF_STATE_GLOBAL` が
  `global-gcp-${GCP_ENVIRONMENT}` で組み立てる（環境 root 側の `gcp-test-infra` /
  `gcp-test-k8s` と同じく環境が入る）

**CI 変数と Runner タグ（staging の分）。** 4本（`GOOGLE_WORKLOAD_IDENTITY_PROVIDER` /
`GOOGLE_PLAN_SERVICE_ACCOUNT` / `GOOGLE_APPLY_SERVICE_ACCOUNT` /
`GOOGLE_PLAN_REFRESH_SERVICE_ACCOUNT`）は環境ごとの scope（test は `gcp-test-*`、staging は
`gcp-staging-*`）で登録する。
`scripts/setup-gcp-test/lib/config.sh` の test 限定の門は外した。staging のパイプラインは
`GCP_ENVIRONMENT=staging` と `GCP_RUNNER_TAG=gcp/staging` を**同時に**パイプライン変数で渡す
（`tags:` は変数を1段しか展開しないため、片方だけだと `before_script` の実行時ガードが落とす）。
staging の環境 root（`terraform/environments/gcp/staging/`）は別に作る。
それまでは staging を指定しても main.tf を読めずに止まる。

## 実行手順

backend の設定は環境変数で渡す。`-backend-config` に PAT を書くと
`.terraform/terraform.tfstate`（backend 設定のキャッシュ）に平文で残るが、環境変数なら残らない
（実測で確認）。`scripts/setup-gcp-test` の `tf_http_env` も同じ形。

```bash
STATE_URL="https://gitlab.com/api/v4/projects/<PROJECT_ID>/terraform/state/gcp-test-infra"
export TF_HTTP_ADDRESS="$STATE_URL"
export TF_HTTP_LOCK_ADDRESS="${STATE_URL}/lock"
export TF_HTTP_UNLOCK_ADDRESS="${STATE_URL}/lock"
export TF_HTTP_LOCK_METHOD="POST"
export TF_HTTP_UNLOCK_METHOD="DELETE"
export TF_HTTP_RETRY_WAIT_MIN="5"
export TF_HTTP_USERNAME="<GITLAB_USERNAME>"
export TF_HTTP_PASSWORD="<GITLAB_ACCESS_TOKEN>"   # api スコープ
```

`TF_HTTP_ADDRESS` と `TF_HTTP_LOCK_ADDRESS` は必ず同じ state を指すこと。1つの `export` 文の中で
直前に設定した変数を参照すると古い値が入り、lock だけ別の state を指す状態になる（lock は通るのに
書き込みだけが 500 で落ちる）。

Cloud SQL の管理者パスワードを渡す変数は無い。`ephemeral "random_password"` で生成され
（`modules/gcp/database/main.tf`）、`password_wo` で書き込まれるため値は state にも plan にも
残らない。ローテーションは `database_master_password_versions` で行う（手順は下記「手順書」）。

```bash
terraform init -input=false -lockfile=readonly
terraform plan
terraform apply
```

過去に `-backend-config` で PAT を渡したことがある場合は、キャッシュに平文で残っているため消すこと
（次回は `init` からやり直しになる）。この root は HTTP backend なので `.terraform/terraform.tfstate`
は backend 設定のキャッシュであり、実 state ではない（local backend の root で同じことをすると
実 state を消すことになる）。

```bash
rm -f .terraform/terraform.tfstate
```

`-out` で保存した plan ファイルも機密値を含むため、同様に削除する。

## 人手の作業

この root には、Terraform の外で人が行う作業がある。

- GitLab Runner の登録・相乗り Runner の追加・トークン入れ替え・障害時の復旧
- Cloud SQL 管理者パスワードの取り出し・ローテーション
- 踏み台から Cloud SQL に管理者で接続する・踏み台に入れる人を増やす
- 既存の Cloud SQL を PSA から PSC へ移行する
- Kong 公開ドメインの NS 委任（親ゾーンへの登録・確認・ゾーン削除時の後始末）

## 夜間停止

止める仕組みは対象によって 2 つに分かれる。

| 対象 | 止める・起こすもの | 時刻（Asia/Tokyo） |
|---|---|---|
| GKE ノードプール、Cloud SQL | CI の `env:stop:gcp` / `env:start:gcp`（`scripts/env-gcp.sh`）。パイプラインスケジュールの変数は `ENV_JOB=stop` / `start` と `CLOUD=gcp`（`./scripts/setup-gcp-test.sh enable-schedules` が登録する。スケジュールは作った人の権限で動くため、その人が権限を失うと有効のままでもパイプラインが作られない。そのときは GitLab の画面で Take ownership する。`enable-schedules` は所有者が active でなければ止まる） | 停止 平日 21:00 と 21:30、起動 平日 9:00 |
| Runner VM、踏み台 VM | Compute Engine のインスタンススケジュール（`instance_schedule.tf`、時刻は `terraform.tfvars` の `instance_schedule`） | 停止 毎日 22:00、起動 平日 8:30 |

- CI のジョブは Runner VM の上で動く。VM の停止はジョブの後、VM の起動はジョブの前でなければならない。VM の操作は最大 15 分遅れて始まるため、時刻を変えるときは 2 つを組で変える（スケジュールの時刻は `scripts/setup-gcp-test/enable-schedules.sh` の `desired_schedules`。片方だけ変えると `setup-gcp-test.spec.sh` が落ちる）。GitLab のスケジュールも定刻から 10 分ほど遅れて始まり（実測）、停止のジョブは 8 分前後かかるため、停止の時刻は VM の停止の 25 分前までに置く。
- 停止のスケジュールは平日だけ。土日は Runner VM が居ないので、毎日にすると土日のジョブが pending のまま失敗し、スケジュールの失敗通知メールが毎週の誤報になる。金曜 21:00 に止めれば月曜 9:00 まで止まっている。
- 21:30 の 2 本目は、21:00 の停止の後、Runner VM が止まる 22:00 までに infra の apply が流れて環境が起きた場合に止め直すためのもの。止まっていれば何も変えずに終わる。21:30〜22:00 に apply を流したときは、手で `env:stop:gcp` を実行する。
- 22:00〜翌 8:30 と土日は GCP Runner が居ないため、GCP 向けの CI ジョブ（plan / apply）は動かない。MR の `terraform_gcp_*_plan` はその間 pending のまま失敗するので、朝に再実行する。22:00 の VM 停止は実行中のジョブを待たず、走っていたジョブは落ちる。
- この Runner VM には別プロジェクトの GCP 向け Runner も載っている（`terraform.tfvars` の `gitlab_runner.extra_runners`）。夜間と土日は別プロジェクトの GCP 向けジョブも動かない。
- `env:stop:gcp` / `env:start:gcp` は infra の apply と同じ `resource_group` に入っているが、k8s 層の apply（`terraform_gcp_k8s_apply`）と `schema:load:gcp` とは別。21:00 前後と 9:00 前後にそれらを実行しない（helm の待ち合わせ中に Pod とノードが消える）。
- Cloud SQL の自動バックアップは止めている間は走らないため、開始時刻を稼働中（`database.backup_start_time`）に置いている。
- 停止は「オートスケールを切る → Pod を消す → Cloud SQL を止める → ノードプールを 0 にする」の順。オートスケールを先に切らないと、消した Pod を載せる増設がリサイズの後に反映されてノードが残る。ノードプールをいきなり 0 にすると Kyverno が他の Pod と一緒に退避され、Kyverno の webhook（Pod の DELETE を `failurePolicy: Fail` で見ている）が kubelet の最終 DELETE を拒否し続けて、GKE がノードの削除を最大 1 時間待つ。先に Kyverno と kube-system 以外の Pod を消しておく。
- 停止中は Terraform と実態がずれる（system プールの台数、app プールのオートスケール、Cloud SQL の `activation_policy`）。停止中に apply を流すと環境が起きる。朝の `env:start:gcp` が tfvars の値に戻す。
- 止めても残る課金: GKE のクラスタ管理料金、Cloud SQL と VM のディスク、Cloud NAT、ロードバランサー、静的 IP。
- 手元から止める・起こす: `./scripts/env-gcp.sh stop` / `./scripts/env-gcp.sh start`（`--dry-run` で実行内容だけ表示）。どちらも kubectl が GKE に届く場所（社内 IP）で、kubeconfig を取得してから実行する。

## Cloud SQL インスタンスの置き換えを伴う変更

管理者パスワードの Secret Manager version（`modules/gcp/database` の
`google_secret_manager_secret_version.db_master`）に付けた `create_before_destroy` は
`google_sql_database_instance` にも届く。隔離ハーネスでの実測では、
この伝播はローテーションと同一 apply かどうかに関係なく効き、**インスタンスの置き換えは常に
`+/-`（create してから destroy）になった**（`create_before_destroy` を外した対照は `-/+`）。
Cloud SQL のインスタンス名はプロジェクト内で一意なので、置き換えを伴う変更
（`encryption_key_name` の後付け = CMEK 導入、`database_version` のメジャー変更など）は
旧インスタンスを消す前に同名で作ろうとして失敗する。PSA/PSC どちらでも変わらない、
`create_before_destroy` 自体に起因する問題であり PSC 化でも解消していない。
該当する変更に着手する前に別途設計が必要（`modules/gcp/database/main.tf` の
`google_secret_manager_secret_version.db_master` 直上コメント (2)(3) を参照）。

伝播を断って `-/+` に戻っても置き換え自体は安全にならない。`google_sql_user` は
インスタンス名（置き換え前後で不変）を参照するため差分が出ず追随しないので、新インスタンスに
`dbadmin` が無いまま state は存在すると言い、Secret Manager には旧パスワードが残る。
Terraform はこのドリフトを報告しない。

## Kong 公開ドメイン（NS 委任）

`base_domain`（`terraform.tfvars`）の権威ゾーンを Cloud DNS に作る（`dns.tf`）。ワイルドカード
A レコードは Kong の L4 LB アドレスに依存するため kubernetes レイヤーが作り、ゾーン名は
`kong_zone_name` output 経由で渡す。親ゾーン `example.com` は AWS Route53 にあるため、
NS 委任は Terraform で閉じず人が行う（上の「人手の作業」）。
委任に使うネームサーバーは `kong_zone_nameservers` output で出す。`scripts/setup-gcp-test.sh` の
`delegate-dns` ステップが、この output から登録コマンドを組み立てて止まり、再開時に親ゾーンの
ネームサーバーへ委任が載ったかを確かめる（委任済みなら何もしない）。

- **公開口が開くのは委任のときではなく kubernetes 層の apply のとき。** Kong の L4 LB は送信元制限を
  持たない（`kubernetes/test/kong` の overlay に `loadBalancerSourceRanges` は無い）ので、HTTPRoute が
  attach された時点で委任前でも LB の IP に `Host` ヘッダーを付ければ到達する。委任が決めるのは
  「名前で引けるか」だけ。
- **ゾーンには `prevent_destroy` が掛かっている。** 作り直すとネームサーバーが変わり、委任をやり直すまで
  名前解決が止まるため。この root に `terraform destroy` をかけるとゾーンの手前で止まる。`base_domain` の
  変更も `dns_name` の作り直し（ForceNew）になるので、`dns.tf` の `lifecycle` ブロックを外すコミットを経由させる。
- **親ゾーン側の NS レコードは Terraform 管理外。** ゾーンを消すときは先に手で消す。

## ネットワーク設計

カスタムモード VPC のため VPC レベルの primary CIDR は存在しません。各サブネット・Secondary Range が個別にレンジを持ちます。

| リソース | CIDR |
|---|---|
| private サブネット（GKE ノードプール） | 10.0.0.0/20 |
| data サブネット（Cloud SQL PSC コンシューマ） | 10.0.16.0/24 |
| GKE Pod Secondary IP Range | 10.1.0.0/16 |
| GKE Service Secondary IP Range | 10.2.0.0/20 |
| GKE コントロールプレーン（Google 管理の peered VPC） | 172.16.0.0/28 |

Cloud SQL の PSC コンシューマエンドポイント（`google_compute_forwarding_rule.psc_consumer`）は
`allow_psc_global_access` を指定していないため既定（無効）で、同一リージョン（`var.region`）
からのみ到達可能。GKE ノードも Dataproc も同じリージョンにあるため現状は問題ないが、PSA には
無かった制約なので将来マルチリージョンに広げる際は明示的な検討が必要。`recreate_closed_psc` も
指定していないため、プロデューサ側のサービスアタッチメントが `CLOSED` になった場合は
forwarding rule の手動再作成が必要になる。

## コントロールプレーン到達制御

| 設定 | 値 | 効果 |
|---|---|---|
| `kubernetes_cluster.enable_private_nodes` | `true` | ノードから外部 IP が外れ、egress が Cloud NAT に集約される |
| Cloud NAT | `MANUAL_ONLY` + 静的 IP | 出口 IP が固定される（`nat_external_ip` output） |
| `master_authorized_networks` | 社内 IP（tfvars）+ Cloud NAT 出口 IP（`main.tf` で自動追加） | コントロールプレーンへの到達元を絞る |
| `kubernetes_cluster.gcp_public_cidrs_access_enabled` | `false` | 許可リストに加えて GCE の公開 IP が素通しになる既定挙動を切る |
| firewall rule（`modules/gcp/kubernetes-cluster`） | `control_plane_to_node_ports`（既定 `[9443]`）、宛先はノードプールの明示タグ | Kyverno / Kong Operator の CRD conversion webhook（9443）へのコントロールプレーン到達を確保する。GKE 既定で許可される 443 / 10250 は対象外。**chart 更新でポートが変わると全リソース作成が弾かれる**ため、ポートを取り直して変数を更新すること |
| Cloud NAT のポート割り当て | `enable_dynamic_port_allocation = true` / `min 64` / `max 8192` | private nodes 化でノード上の全 Pod の egress が VM 単位のポート割り当て（既定 64）を共有する。`*.googleapis.com` は Private Google Access で NAT を通らないが `ghcr.io` / `docker.io` / `quay.io` / `registry.k8s.io` 宛の image pull は NAT を通る |

apply 後に実値を確認する。

```bash
# 出口 IP が google_compute_address と一致すること
gcloud compute routers get-nat-ip-info my-infra-test-router \
  --region=asia-northeast1 --project=my-infra-test

# 許可リストと gcpPublicCidrsAccessEnabled を確認
gcloud container clusters describe my-infra-test-cluster \
  --region=asia-northeast1 --project=my-infra-test \
  --format='yaml(masterAuthorizedNetworksConfig)'

# 動的ポート割り当てが有効で endpoint independent mapping が無効であること
gcloud compute routers nats describe my-infra-test-nat \
  --router=my-infra-test-router --region=asia-northeast1 --project=my-infra-test \
  --format='yaml(enableDynamicPortAllocation,enableEndpointIndependentMapping,minPortsPerVm,maxPortsPerVm)'
```

NAT のポートが枯渇すると `log_config`（`ERRORS_ONLY`）に `DROPPED` として出る。image pull がタイムアウトする症状が出たらここを見る。

```bash
gcloud logging read \
  'resource.type="nat_gateway" AND jsonPayload.allocation_status="DROPPED"' \
  --project=my-infra-test --limit=20
```

**社内 WiFi の IP を変更するときは `aws/test` と `gcp/test` の tfvars 両方を直すこと。** 片方だけ直すともう片方が無言で残る（Terraform に root を跨ぐ共有機構が無いため重複自体は避けられない）。

**クラスター再作成を伴う変更**（`master_ipv4_cidr_block` や `enable_private_nodes` の変更等）を apply する前に、`environments/gcp/test/kubernetes` の state に `mode: managed` の `google_*` リソースが増えていないことを確認すること。増えている場合、k8s 層の state を削除して作り直す前提が崩れる。

## VPC フローログ

`modules/gcp/network` の `enable_vpc_flow_logs`（サンプリング 1.0・10 分集約。AWS の既定 600 秒に合わせた）で Cloud Logging に出し、`flow-logs.tf` が
Cloud Logging のバケット `my-infra-test-flow-logs-<4 桁の 16 進>`（90 日）と Log Sink（`compute.googleapis.com/vpc_flows`）を作る。
Kong のアクセスログは下の「Kong のアクセスログ」の別バケットに置く。LB のログは別の作業で Sink の filter に足す。

- 「全件」は「二次サンプリングを掛けない（設定できる範囲で最大）」の意味。GCP のフローログにはプラットフォーム側の一次サンプリングがあり、
  パケットの少ない接続は `flow_sampling = 1.0` でも記録されないことがある。「すべての接続が必ず残る」ことは GCP では満たせない。
- バケット ID の接尾辞は `random_id`。Log バケットは削除後 7 日間 ID を再利用できないが、teardown で state ごと消えて作り直すと
  別の ID になるので、7 日以内の再構築でも予約に当たらない。古いバケットは削除予約のまま 7 日で消える。
- Sink は複製なので `_Default` バケットにも同じログが 30 日残る（課金も二重）。除外するかは課金の実測後に決める。
- 権限（`logging.buckets.*` / `logging.sinks.*`）は `terraform/global/gcp` の `ci_apply_permissions`。
  global は CI から apply しないので、この変更を main に入れる前にローカルで apply する。

## データアクセスログ

`audit-logging.tf`（中身は `modules/gcp/audit-logging`）が、iam・cloudkms・cloudsql・storage の
データアクセスログ（ADMIN_READ・DATA_READ・DATA_WRITE）を有効にし、そのサービスの記録だけを Log Sink で GCS の
`my-infra-test-audit-logs`（90 日で NEARLINE、400 日で削除。Google 管理鍵）へ送る。VPC フローログ（上）とは保存先が違う。

- audit config のサービス名は、API を有効にするときの名前と違うことがある。Cloud SQL は `cloudsql.googleapis.com`
  （`sqladmin` は 400）。なりすまし（`GenerateAccessToken` など）の記録は `iam` を有効にすると `iamcredentials` の名前で残り、
  `iamcredentials` 単独では有効にできない（400）。Sink の filter には `iamcredentials` をモジュールが足す。

- 量の大きいのは storage と cloudkms（Vault の自動 unseal）。`_Default` にも 30 日残るので課金は二重。1 日の量は apply 後に Logs Explorer か
  `gcloud logging read 'log_id("cloudaudit.googleapis.com/data_access")' --freshness=1d` で測る。
- apply 後は、audit バケットの中身に audit バケット自身への書き込み由来のエントリ（Sink の書き込みが storage の DATA_WRITE として
  戻る循環）が混ざっていないかも見る。公式ドキュメントでは循環の有無を確かめられていない。
- バケットの既定付与 projectViewer の読み取りは外してある（全ブランチ用の plan SA に監査ログを読ませない）。
- **teardown の前に**: バケットは `force_destroy = false` でオブジェクトが入るため、空でないと destroy が落ち、固定名のバケットが残る。
  teardown の前にバケットを空にするか退避する。state から外して作り直すと名前が衝突するので `terraform import` する。
- Sink の配送が止まったこと（IAM が外れた・filter 不正）を知らせる経路は無い（L-1〜L-5 は Admin Activity ログを見る）。

## Kong のアクセスログ

test は日常の確認を GitLab Observability に一本化しているが、保持期間の保証が無いので、90 日分は入れておくだけの置き場を
`kong-access-logs.tf` が作る。

- 書くのは Alloy（kubernetes 層）。秘密を伏せた後の Kong の proxy の行を、Telemetry API（OTLP）でログ名 `kong-access` に書く。
  権限は `workload_identities.alloy`（`roles/logging.logWriter`。ログの書き込みはバケット単位に絞れないのでプロジェクト全体）
- Sink（`log_id("kong-access")`）が Cloud Logging のバケット `my-infra-test-kong-access-logs-<4 桁の 16 進>`（90 日、Log Analytics 有効）に集める
- `_Default` からは Kong の proxy のログを外す（GKE のエージェントが取り込む伏せる前の行と、`kong-access` の二重取り込みの両方）
- 調べるときだけ Log Analytics で SQL を書く。ログ名は `kong_access_log_id` output で kubernetes 層に渡す（書き直さない）
- この層の apply から kubernetes 層の apply までの間、Kong の proxy のログは Cloud Logging に残らない（GitLab Observability には残る）。続けて apply する
- `_Default` にこの apply より前に入った Kong の proxy の行（Cookie・OIDC の `code` が伏せられていない）は、除外では消えず、保持期限の 30 日まで残る。
  Cloud Logging はログを 1 件ずつ消せないので、30 日で消えるのを待つ。それまでは `roles/logging.viewer` 以上を持つ人が読める。
  test だけの扱いで、OIDC の `code` は 1 回しか使えない。Cookie のセッション値は有効期限が切れるまで使い回せるため、期限は Kong / IdP の設定で確かめる

## kubernetes レイヤーとの依存関係

`environments/gcp/test/kubernetes` は `data.terraform_remote_state.infra` でこのレイヤーの state を、
platform 契約（`platform` / `platform_secrets`）経由で参照する。
`data.terraform_remote_state.infra` の `lifecycle.postcondition` が
`platform.cloud_provider` / `platform.environment` を検証するため、以下の順序で apply すること。

1. `environments/gcp/test/infra` を apply → `platform` output と、Vault の GCP auth が使う
   `bastion_service_account_email` / `ci_plan_refresh_sa_email` / `ci_apply_sa_email` が state に記録される
2. `environments/gcp/test/kubernetes` の plan / apply が正常に実行可能になる

infra の state に `platform` output がまだ無い場合、kubernetes レイヤーの plan は
`Error: Resource postcondition failed` / `infra state に platform / platform_secrets output がありません。` で exit 1 になる
（`can(self.outputs.platform.cloud_provider) && can(self.outputs.platform_secrets)` の postcondition が原因を名指しする）。
同じ診断に `Error: Unsupported attribute` も並ぶ（後続 2 つの postcondition は `condition` /
`error_message` とも `self.outputs.platform` を展開するため）。
infra レイヤーを先に apply して state を更新してから、kubernetes レイヤーの plan / apply を実行すること。

SA email 3 本は `module.gcp_vault_auth` の `bound_service_accounts` が読む。専用の
postcondition（`data.terraform_remote_state.infra` の SA メール形式検証）が3本を名指しして
診断するため、infra を先に apply していない場合は `ci_plan_refresh_sa_email / ci_apply_sa_email /
bastion_service_account_email が無いか SA メールの形になっていません` というエラーで原因が分かる。

postcondition が失敗した場合（`tf_state_address` が別クラウド・別環境の infra state を指している場合）は
`Error: Resource postcondition failed` で plan / apply とも exit 1 になる（`check` ブロックではなく
`postcondition` を使っているため、Warning に流れて通過することはない。Terraform 1.14.8 で実測）。

> **GCP_TF_STATE_NAME_K8S について**: kubernetes レイヤーの state `gcp-test-k8s` は実在し、`.gitlab-ci.yml` が `GCP_TF_STATE_NAME_K8S: "gcp-${GCP_ENVIRONMENT}-k8s"` として参照する（AWS の `aws-${ENVIRONMENT}-k8s` と同じ命名）。

## 監査ログのアラートの初回の手順

`audit-log-alerts.tf`（`modules/gcp/audit-log-alerts`）は、監査ログの 5 つの操作（L-1 SA キーの作成、L-2 IAM の権限昇格、L-3 KMS 鍵の無効化・破棄、L-4 GKE の承認済みネットワークの変更、L-5 Cloud SQL の公開 IP・認可済みネットワーク）を Slack に通知する。Slack のトークンは state にも tfvars にも置かず、Secret Manager に手で登録した値を `ephemeral` で読んで `auth_token_wo` で渡す。

`terraform.tfvars` は `audit_log_alerts.enabled = true`。apply は Secret の版（`slack_token_secret_version`）を読むので、版が無いと infra の apply が落ちる。Secret はこの層が作るので、destroy すると版ごと消える。

1. CI の apply 用 SA に `monitoring.*` の権限（`global/gcp` の `ci_apply_permissions`）があることを確かめる（無いと通知チャネル・ポリシーの作成が 403 で落ちる）。global を作り直したときは global を先に apply する
2. Slack アプリの Bot User OAuth Token（`xoxb-`、`chat:write`）を用意し、ボットを `slack_channel_name` のチャンネルに入れる
3. `./scripts/setup-gcp-test.sh bootstrap-alert-token` を流す。Secret が無ければ入れ物だけを `-target` で先に作り、トークンを貼るよう求めて版として登録する。登録済みなら何もしない（`all` では `apply-infra` の直前に走る）。手で入れるなら次でもよい（登録された版の番号が `slack_token_secret_version` と同じであること）

   ```bash
   read -rs SLACK_BOT_TOKEN && printf %s "$SLACK_BOT_TOKEN" | gcloud secrets versions add my-infra-test-slack-alert-token --data-file=- --project=my-infra-test; unset SLACK_BOT_TOKEN
   ```

4. infra を apply する（`all` なら `apply-infra`、普段は CI）
5. トークンを差し替えるときは、新しい版を登録した後、`slack_token_secret_version` を登録で返った版の番号に上げて apply する（上げないと通知チャネルに反映されず、通知が黙って止まる）
6. 通知先のチャンネルを替えるとき（GCP test は検証のため個人の times に送っている。担当が替わる・共有のチャンネルに移すとき）は、先にボットを新しいチャンネルに入れ、`terraform.tfvars` の `slack_channel_name` を替えて apply する。トークンは同じなので Secret の版も `slack_token_secret_version` も触らない。apply 後に L-1 などを 1 つ鳴らして新しいチャンネルに届くことを確かめてから、古いチャンネルからボットを外す

### 確かめ方（鳴る操作と鳴らない操作の両方）

どれも検証用のリソースで行い、終わったら戻す。フィルタの根拠と未確認の箇所は `modules/gcp/audit-log-alerts/main.tf` の冒頭に書いてある。

| ID | 鳴る操作 | 鳴らない操作（陰性対照） |
|---|---|---|
| L-1 | 検証用 SA にキーを作って消す | キーを作らずに SA だけ作って消す |
| L-2 (a) | 検証用 SA に `roles/editor` を付けて外す | `roles/viewer` を付けて外す |
| L-2 (b) | 検証用 SA のリソースに `roles/iam.serviceAccountTokenCreator` を付けて外す | — |
| L-3 | 検証用の KMS 鍵のバージョンを無効化して戻す | 鍵のラベルを変える |
| L-4 | 承認済みネットワークに検証用の CIDR を足して戻す | クラスタのラベルの変更（SetLabels） |
| L-5 | 公開 IP の有効化、`0.0.0.0/0` の追加（フィルタは 実ログで確認済み。Slack への到達は未確認） | `192.0.2.0/24` の追加、バックアップ時刻の変更 |

通知が届いたら、`terraform state pull` の中にトークンの値が無いことも確かめる。

### 通知が止まったときの検知（N-1）

トークンの失効・ボットのチャンネルからの退出で Slack に届かなくなったときは、Cloud Monitoring が通知の送信失敗を `notification_channel_events` のログに ERROR で残す。N-1 はそれを `failure_email`（tfvars）のメールで知らせる（Slack では知らせられない）。この Slack チャネルに限らず、プロジェクト内のすべての通知チャネルの送信失敗が対象（後から入る通知チャネルの失敗も同じメールに届く）。**GCP test で確認した**: ボットを通知先のチャンネルから外して L-1 を鳴らすと、`notification_channel_events` に `not_in_channel`（ERROR）が出て、約 1 分半後に N-1 のインシデントが開き、`failure_email` にメールが届いた（確かめ終わったらボットを入れ直す）。**`failure_email` に group は使えない**: メールの送信元（`alerting-noreply@google.com`）は組織の外で、group の「投稿できるユーザー」が「組織全体」までしか選べない場合、受け付けられず届かない（`my-infra-operators` で実測。個人のアドレスには届いた）。N-1 のインシデントが開いたままだと、続く送信失敗では通知が増えない（`auto_close_seconds` の 1800 秒で閉じる。確かめ直すときは手で閉じる）。`enabled = false` のままの放置は検知しない。

### MR の plan はトークンを読まない

MR の plan（全ブランチから使える plan 用 SA）には Slack のトークンを読ませない。`.gitlab-ci.yml` の `terraform_gcp_infra_plan` が MR では `TF_VAR_audit_log_alerts_read_token=false` を渡し、`auth_token_wo` には保存されない目印の値が入る（plan に差分は出ない）。main の plan（push と web）は `rules:` の `variables:` で main 限定の plan(refresh) SA に替えて `true` で読む。その SA にはこの Secret 1 本だけの読み取りを `token_reader_members` で与えてある（Secret と同じ apply で作る）。apply 用 SA にも同じ付与がある（`global/gcp` を apply する前に付いていること）。apply のジョブと手元も既定（`true`）で読む（`setup-gcp-test.sh` の `apply-infra` は、保存しない確認用の plan だけを plan SA・`false` で取り、plan 用ロールの確認に使う。この確認は Secret の読み取りを見ない（`false` で読まないため）。apply する plan は apply SA・既定の `true` で取る。`setup-gcp-test.sh` の apply には、手元で `false` を渡す経路を止める guard は無い。手で `TF_VAR_audit_log_alerts_read_token=false` を export したシェルで流さない）。**`false` のまま apply しない**（作成時に目印が送られ、通知が届かなくなる）。apply のジョブは、環境変数が `false`、`TF_CLI_ARGS` / `TF_CLI_ARGS_apply` にこの変数名か `-var-file` がある、root の `*.tfvars` / `*.tfvars.json` にこの変数がある、のどれかなら止める。止まらないのは、モジュールの呼び出しに `read_token = false` を直書きする・root の変数の既定を `false` に変える、の `.tf` の変更で、どちらもしない（tfvars にもこの変数は書かない）。`enabled = true` の状態をマージする前に、Secret に `slack_token_secret_version` の版を登録しておく（無いと、マージ後の main の plan が読み取りで赤になり、forward-fix まで apply を play できない）。`enabled = true` にする MR の plan は、トークンの読み取りが通ることを確かめない。確かめるのは、マージ後の main の plan（apply を押す前に赤で分かる）と手元の plan（`true`）。main の plan が読み取りで落ちている間は、この root の apply を play できない（apply は main の plan を needs に持つ）。直すのは forward-fix の MR。
