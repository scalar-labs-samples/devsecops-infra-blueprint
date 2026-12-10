# GCP Test 環境 — Kubernetes レイヤー（Terraform）

GKE クラスターの上に載る Helm リリースと Kubernetes リソースを管理するルートモジュールです。
L1（VPC・GKE・Cloud SQL 等）は `../infra` が管理します。

## 構成ファイル

| ファイル | 用途 |
|---|---|
| `backend.tf` | GitLab HTTP バックエンド設定 |
| `versions.tf` | Terraform / プロバイダーバージョン固定 |
| `providers.tf` | Google / Kubernetes / Helm / kubectl / Vault プロバイダー設定 |
| `variables.tf` | 入力変数定義 |
| `main.tf` | Helm リリースと Kubernetes リソース |
| `ci-plan-rbac.tf` | CI の plan（refresh あり）用 SA への Kubernetes RBAC |
| `outputs.tf` | 空（このルートは output を持たない。tflint の標準構成チェックのために置く） |
| `terraform.tfvars` | 環境固有の実値 |

## infra レイヤーとの依存関係

このレイヤーは `data.terraform_remote_state.infra` で `../infra` の state を、platform 契約（`platform` /
`platform_secrets`）経由で参照します。
**infra を先に apply しないと plan が失敗します。**理由と `lifecycle.postcondition` による
cloud / environment 照合の挙動は [../infra/README.md](../infra/README.md) の
「kubernetes レイヤーとの依存関係」を参照してください。

**`base_domain` が設定されている間は、Kong の ingress Service を 1 件に特定できて LB の IP が
付いていないと plan / apply が失敗します。**ワイルドカード A レコード（`google_dns_record_set.kong`）の
`precondition` が止めるもので、エラーは「Kong の ingress Service を 1 件に特定できません」または
「Kong の LB アドレスが ipv4 の形になっていません」で始まります。Kong は Terraform ではなく
`scripts/setup-gcp-test/apply-kong.sh` が適用し、そのスクリプトはこのレイヤーが入れる
Kong Operator と Gateway API CRD を前提にするため、Kong が居ない間は
`kong_wildcard_record_enabled = false` で A レコードだけを外して apply します。

| 場面 | 手順 |
|---|---|
| 初回構築（Kong 未適用） | `terraform apply -var kong_wildcard_record_enabled=false` → `apply-kong.sh` → `kubectl get svc -n kong` の EXTERNAL-IP が付いたら素の `terraform apply` |
| Kong を消している間に別の変更を apply する | `-var kong_wildcard_record_enabled=false` で apply（A レコードは削除される）。Kong を戻したら素の apply で作り直す |
| CI の `terraform_gcp_k8s_apply` で上の 1 手目を行う | Run pipeline の変数に `TF_VAR_kong_wildcard_record_enabled=false` を入れる |

CAA レコード（`google_dns_record_set.kong_caa`）は Kong に依存しないので、この変数に関係なく作ります。

**scalardb / scalardb-analytics / keycloak（keycloak-config-cli を含む）/ monitoring の release は、Vault の KV と Cloud SQL のロールが無いと
作れません**（一覧は `main.tf` の `local.vault_consumer_charts`）。いずれも atomic の helm release で、Secret が揃わず Pod が Ready にならないまま timeout（最大 20 分）して
ロールバックします。KV とロールはこのレイヤーが立てた Vault に人が入れるため、更地からの 1 回目の apply では
`vault_consumers_enabled = false` でこれらだけを外します。kubecost の Kong + Keycloak での公開は
Keycloak が無いと成り立たないため、同じ apply では公開しません（kubecost 本体は作ります）。

| 場面 | 手順 |
|---|---|
| 初回構築（Vault が空） | `terraform apply -var kong_wildcard_record_enabled=false -var vault_consumers_enabled=false`（Vault の初期化と復旧の手順の 3）→ `setup-gcp-test.sh` の `put-vault-secrets` / `create-db-roles` → 素の apply（CI の `terraform_gcp_k8s_apply`） |
| 既存環境 | 使わない。`false` で apply するとこれらの release を削除する（データは Cloud SQL に残るが、素の apply まで止まる） |

`false` は `TF_VAR_vault_bootstrap_token`（root token）を渡し、`TF_VAR_vault_login_jwt` を渡していないときだけ受け付けます。
CI の `terraform_gcp_k8s_apply` は GCP auth のために必ず jwt を渡すため、Run pipeline の変数で `false` を渡しても
validation で止まります（AWS test の構築中にプロジェクトの CI 変数 `TF_VAR_vault_bootstrap_token` が入っていても同じ）。

AWS test は同じ場面で tfvars の `helm_charts.*.enabled` を書き換える方式です（`scripts/setup-test.sh` の Phase 1。外す対象も 4 コンポーネントで異なる）。
GCP test は main へのコミットを要らなくするため `-var` にしています。
Kong を消した後の `terraform destroy` は条件を評価しないので止まりません
（破棄の順序は同スクリプト冒頭のコメント）。

## 変数

`terraform.tfvars` に置くのは環境固有かつ非機密の値だけです。infra state のアドレスとトークンは
機密を含むため tfvars に書かず、環境変数で渡します。

| 変数 | 既定 | 渡し方 |
|---|---|---|
| `cloud` | なし（必須） | `terraform.tfvars`（`"gcp"` 固定）。infra state の `platform.cloud_provider` との照合に使う |
| `environment` | なし（必須） | `terraform.tfvars` |
| `project_id` | なし（必須） | `terraform.tfvars`。CI 変数には出しません（理由は [../infra/README.md](../infra/README.md) の「プロジェクト識別子と CI SA の扱い」） |
| `region` | なし（必須） | `terraform.tfvars` |
| `helm_charts` | なし（必須） | `terraform.tfvars` |
| `gateway_api_crds_version` | なし（必須） | `terraform.tfvars` |
| `kong_wildcard_record_enabled` | `true` | tfvars には書かない。Kong が居ない間だけ `-var` / `TF_VAR_kong_wildcard_record_enabled=false` で渡す（上記） |
| `vault_consumers_enabled` | `true` | tfvars には書かない。更地からの 1 回目の apply だけ `-var vault_consumers_enabled=false` で渡す。`vault_bootstrap_token` が空か `vault_login_jwt` が入っていると validation で止まる（上記） |
| `keycloak_config_cli_image` | なし（必須） | `terraform.tfvars`。タグ + digest の完全なイメージ参照 |
| `tf_state_address` | なし（必須） | `TF_VAR_tf_state_address`。infra レイヤーの state アドレス |
| `tf_state_password` | `""`（`sensitive`） | CI だけが `TF_VAR_tf_state_password`（`CI_JOB_TOKEN`）で渡す。**手元では渡さない**（下記「実行手順」） |
| `vault_address` | `http://localhost:8200` | 既定のまま使う（下記）。CI も `TF_VAR_vault_address` として明示的に渡すが値は既定と同じ |
| `vault_version_override` | `""`（空なら Vault から取得） | CI の Vault に認証しない plan ジョブだけが、tfvars の `allowed_images` の `hashicorp/vault` タグから導出して `TF_VAR_vault_version_override` で渡す（理由は `variables.tf` のコメント） |
| `vault_bootstrap_token` | `""` | 初回 bootstrap 時のみ `TF_VAR_vault_bootstrap_token`。通常運用では空のまま |
| `vault_login_jwt` | `""`（`sensitive`） | `TF_VAR_vault_login_jwt`。`scripts/setup-gcp-test/vault-login-jwt.sh <mode>` の出力をそのまま入れる。CI は plan_refresh / apply のみ設定する（下記） |
| `vault_login_role` | `""`（空なら Vault へ接続しない） | `TF_VAR_vault_login_role`。上の `<mode>` と**対で**渡す（`plan_refresh` → `gitlab-ci-plan-<env>` / `apply` → `gitlab-ci-<env>`）。role 名は JWT の `aud`（`https://vault/<role>`）と後方一致で照合されるため、片方だけ渡すと login が拒否される。空のときは `auth_login_gcp` 自体を生成しない（apply 用 write role へは倒さない） |

## CI ジョブ

このレイヤーには plan が 2 本あります。分かれているのは**権限の範囲が違う**ためで、
見せる内容の違いではありません。

| ジョブ | 契機 | SA | refresh | 見えるもの |
|---|---|---|---|---|
| `terraform_gcp_k8s_plan` | MR | `ci_plan`（全ブランチ） | `-refresh=false` | コードと state の差分 |
| `terraform_gcp_k8s_plan_refresh` | main push / main の手動実行 | `ci_plan_refresh`（main 限定） | あり | 上記 + 実クラスターとの乖離（ドリフト） |
| `terraform_gcp_k8s_apply` | main・手動 play | `ci_apply`（main 限定） | あり | — |

`helm_release` の refresh は helm リリース Secret を読みますが、RBAC の `list` は
`resourceNames` で絞れないため、必要になる権限は「対象 namespace の**全** Secret の読み取り」
です。`ci_plan` は WIF の principalSet が `attribute.project_path` だけで全ブランチから
impersonate できるので、この権限を持たせるとブランチを push できる人が誰でも plan ジョブの
`script:` を書き換えて Secret を読めます。そのため RBAC は main 限定の `ci_plan_refresh` に
だけ与え、MR の plan は refresh を止めています（`ci-plan-rbac.tf` の冒頭コメント）。

**MR の plan はドリフトを検出しません。** ローカル apply やコンソール操作による乖離は
main にマージされたあとの `terraform_gcp_k8s_plan_refresh` で初めて出ます。

### 運用上の注意

- plan / apply はいずれも `gcp/test` タグの Runner（`modules/gcp/gitlab-runner` の
  **単一 VM**）と GKE コントロールプレーンへの到達性を必要とし、`allow_failure` は付いていません。
  `changes:` に `.gitlab-ci.yml` が入っているため、**GCP と無関係な CI 定義の変更でも
  この 2 本が走ります**。Runner VM が停止している、または GKE が到達不能な間は、GCP に
  関係ない MR もマージできません。
- plan も state lock を取ります。`-lock-timeout=5m` を付けてあるので、ローカル apply や
  他の MR の plan と重なっても 5 分までは待ちます。それを超えたら実際に誰かが掴んでいます。
- apply 2 本は `needs` で繋がっています（`terraform_gcp_infra_plan` →
  `terraform_gcp_infra_apply` → `terraform_gcp_k8s_apply`）。plan ステージ全体の成功は
  待ちません。`terraform_gcp_k8s_plan_refresh` はドリフトを**赤で知らせる**ジョブなので、
  それが落ちている間に直す手段（apply）まで閉じると詰むためです。
  **この連鎖に k8s の plan は入っていません。** `terraform_gcp_k8s_plan_refresh` のログを
  読んでから play するのは人の責任です（apply 後チェックリスト）。
- `terraform_gcp_k8s_plan_refresh` の plan は**差分ゼロになりません**。意図した差分が
  毎回出るため、「それ以外が出ていないか」で読みます。常に出る項目の一覧は
  `.gitlab-ci.yml` の `terraform_gcp_k8s_plan_refresh` 直前のコメントにあります。

## helm release を新規に有効化するときの注意（CRD 初回導入の順序）

`helm_charts.<component>.enabled` を `false` → `true` にするコンポーネントが `kubernetes_manifest`
（`external_secrets` の `ExternalSecret` / `ClusterSecretStore` 等）を使う場合、**そのコンポーネントが
依存する CRD を先に apply して、CRD がクラスターに登録済みの状態にしてから有効化すること**。
`kubernetes_manifest` は plan 時に対象 GVK をクラスターへ問い合わせるため、CRD の初回導入と
それを使うリソースの有効化を同一 apply に含めると失敗する（ESO の `external-secrets.io/v1` を
先に apply してから `scalardb.enabled = true` にする、という順序が必要だった）。

ScalarDB のスキーマ投入は `schema:load:gcp`（`.gitlab-ci.yml`、`schema` ステージ、manual）で行う。
マニフェスト（`kubernetes/test/scalardb/schema-loader-*.yaml`）は AWS と共有し、変わるのは
「流し方」だけ。

- **main のパイプラインでだけ play できる。** apply 用 SA（`ci_apply`）の WIF が main 限定のため、
  MR や main 以外の Run pipeline では認証で落ちる。Run pipeline は main で `CLOUD=gcp` にする（`CLOUD` 未指定だと `ENVIRONMENT` を選ばない限りパイプラインが作られない）
- `terraform_gcp_k8s_apply` と同じ resource group に入っており、apply の実行中に play すると apply の完了を
  待ってから走る（同じジョブの同時実行も1本ずつになる）。apply より先に play した場合は先に走る
- `terraform_gcp_k8s_apply` の完了が前提（`scalardb` namespace と `scalardb-secret`）。無ければ
  Job を作る前に ERROR で止まる。同じパイプラインで apply を押す必要は無い（`needs: []`）
- 成否は CI ジョブのステータスで判定する。Job は `ttlSecondsAfterFinished: 300` で消えるため、
  後から `kubectl get job` / `kubectl logs` では確認できない。スキーマローダのログは after_script が
  ジョブログに残す

手元で直接流す場合は、infra root の init（下の「実行手順」の `TF_HTTP_*` を **infra の state 名**
`gcp-test-infra` で export してから `terraform -chdir=terraform/environments/gcp/test/infra init`）と
kubeconfig の取得（`gcloud container clusters get-credentials my-infra-test-cluster --region
asia-northeast1 --project my-infra-test`）を済ませてから次を流す（`envsubst` に
`${APP_DB_ENDPOINT}` の引数を渡さないと `SCALAR_DB_USERNAME` 等まで空展開されるので注意。CI の image には envsubst が無いため、`schema:load:gcp` は同じ置換を sed で行う）:

```bash
APP_DB_ENDPOINT="$(terraform -chdir=terraform/environments/gcp/test/infra \
  output -json platform_secrets \
  | python3 -c 'import json,sys; print(json.load(sys.stdin)["database_endpoints"]["app-db"])')"
export APP_DB_ENDPOINT
kubectl apply -f kubernetes/test/scalardb/schema-loader-configmap.yaml
kubectl delete job/scalardb-schema-loader -n scalardb --ignore-not-found
envsubst '${APP_DB_ENDPOINT}' < kubernetes/test/scalardb/schema-loader-job.yaml | kubectl apply -f -
kubectl wait --for=condition=complete --timeout=300s job/scalardb-schema-loader -n scalardb
kubectl logs -n scalardb -l job-name=scalardb-schema-loader --tail=-1
```

## Vault への到達

GCP の Vault は `service.type: ClusterIP` です（`terraform/charts/vault/values-gcpckms.yaml`）。
**NodePort は存在しません。**ローカル実行時は port-forward した上で `vault_address` を既定値のまま使います。

```bash
kubectl port-forward -n vault svc/vault 8200:8200
```

port-forward は GKE のコントロールプレーンに到達できることが前提です。`master_authorized_networks`
は社内 IP と Cloud NAT 出口 IP に絞られている（[../infra/README.md](../infra/README.md) の
「コントロールプレーン到達制御」）ため、この手順は社内ネットワークから実行します。

CI からの到達方式は決着済み: **NodePort ではなく `kubectl port-forward`**。
理由は① NodePort は VPC 内からしか届かず手元 apply に第2経路が要る ② Kyverno の
`restrict-service-type`（Enforce）の除外リストに依存したくない、の2点。AWS の k8s ジョブが
`.gitlab-ci.yml` で NodePort アドレスを設定するロジックは GCP には使えない
（GCP の Vault は ClusterIP のため）。

`.gitlab-ci.yml` の `.gcp_terraform_k8s_vault_base` は `VAULT_LOGIN_MODE` を上書きしたジョブ
（`terraform_gcp_k8s_plan_refresh` = `plan_refresh` / `terraform_gcp_k8s_apply` = `apply`）
でだけ、GKE の kubeconfig を取得した上で
`kubectl port-forward svc/vault -n vault 8200:8200` を張り、`TF_VAR_vault_address` に
`http://localhost:8200`（既定値と同じ）を明示的に渡します。MR の plan である
`terraform_gcp_k8s_plan` は Vault に到達せず、代わりに `TF_VAR_vault_version_override` で
Vault のサーバー版を渡します（`skip_child_token = true` により未接続でも provider の
configure 自体は成功しますが、それだけでは足りません。理由は下の
「認証しない plan と provider の panic」）。テンプレート側の既定は
`VAULT_LOGIN_MODE: ""`（Vault に触らない）なので、このテンプレートを継承するジョブを
増やしても、上書きを書かない限り Vault へのログインは起きません。

### 認証しない plan と provider の panic

`module.vault` を apply したあとは、**Vault に認証しない plan は `-refresh=false` でも
provider ごと落ちます**（実際に発生した）。

`vault_kubernetes_auth_backend_config` の `CustomizeDiff` は、そのリソースが state に
ある（`diff.Id() != ""`）ときだけ本体が走り、中で `GetVaultVersion()` を呼びます。この関数は
版を取れないと error ではなく **nil を返す**ため、直後の `GreaterThanOrEqual` が nil
pointer で SIGSEGV になります（provider 4.8.0 / 最新の 5.11.0 とも同じコード）。

回避に使えるのは `vault_version_override` **だけ**です。

- `skip_get_vault_version = true` は版を nil のままにするので効きません。
- Vault へ**到達**できるだけでも足りません。版の取得は `setClient()` →
  `LookupSelf` を通る token 必須の経路で、未認証の `/v1/sys/seal-status` には落ちません。

したがって MR の plan に Vault 到達性を持たせても、plan 用 SA の Vault role まで
用意しない限り解決しません。この root は「認証するジョブは実サーバーから版を取り、認証しないジョブだけ
`vault_version_override` を渡す」形にしています。渡す値は CI に直書きせず、この root の
`terraform.tfvars` の Kyverno `allowed_images` にある `hashicorp/vault:<tag>` から
実行時に導出します（タグを 2 箇所に置くと Vault を上げたとき片方だけ古くなり、
plan だけが別の版で判断するため）。認証する 2 ジョブ側は、CI 変数やパイプライン変数から
この値が渡されていたら before_script で落とします。

`kubectl port-forward` 自体は `pods/portforward` サブリソースへの権限（IAM では
`container.pods.get/list` より上の Kubernetes Engine Developer 相当）が要ります。
`terraform_gcp_k8s_apply`（`roles/container.admin`）は元から持ちますが、
`terraform_gcp_k8s_plan_refresh`（`roles/viewer` 相当の read-only SA）は持たないため、
`ci-plan-rbac.tf` の `kubernetes_role.ci_plan_refresh_vault_portforward` が `vault`
namespace に限定して `pods/portforward` の `create` を与えています（AWS staging の
専用 ClusterRole `portforward_only` と同じ形。IAM 側には足さない理由は上の
`ci_plan_refresh_helm_release_read` と同じ）。この Role が無いと port-forward 自体が
403 になり、症状は「Vault not ready via port-forward after 60s（応答なし）」に化けて
原因が読み取れません。

Vault ログイン用 JWT は `scripts/setup-gcp-test/vault-login-jwt.sh` が発行し、
`TF_VAR_vault_login_jwt` / `TF_VAR_vault_login_role` として渡します。role 名はジョブ種別で
変わります（`plan_refresh` → `gitlab-ci-plan-<environment>`（read-only）、`apply` →
`gitlab-ci-<environment>`（write））。**JWT の `aud` と `TF_VAR_vault_login_role` が食い違うと
Vault は login を拒否します。** どちらも同じスクリプトの同じ分岐から出るので、
片方だけ変えないこと。

`TF_VAR_vault_login_role` を渡さなかった場合は `auth_login_gcp` ブロック自体が生成されず、
Vault へ接続しません（write role へフォールバックしない。`providers.tf` の `for_each` 条件）。

### Vault が無い / 到達できないときは人が手元で apply する（初回と復旧の両方）

**この手順は初回 bootstrap と、Vault Pod を失ったあとの復旧の両方で使います。**
ノード退避・PVC 障害・環境の停止明けなど、Vault Pod が消えるたびに同じ順序が要ります。

`helm_charts.vault.enabled = true` のとき、`terraform_gcp_k8s_plan_refresh` /
`terraform_gcp_k8s_apply` は before_script で Vault が ready にならないと**その場で落ちます**
（Vault へ到達できないまま apply を進めないため）。Vault の Pod と GCP auth method 自体を
作るのはこの root の apply なので、**Vault が無い状態では CI だけで前に進めません。**
`enabled = false` に倒す逃げ道もありません（Vault ごと消えるため）。

このガードは `VAULT_LOGIN_MODE`（ジョブ変数）だけを見て発火し、`helm_charts.vault.enabled`
（tfvars）は見ません。test は常に Vault が有効な前提なので、この2つは事実上一致していますが、
Vault 無効の環境が増えると「tfvars で無効化してもガードは働く」ことになります。
現時点では対応する環境が無いため意図的に対応していません。該当する環境が実際に
できた時点で、tfvars を読んで `helm_charts.vault.enabled = false` ならガードごとスキップする
判断が必要か見直してください。

人が手元で Vault の Pod だけを `-target` で立て、初期化・GCP auth method の作成・Recovery Key の保管まで
通してから CI（GCP auth method）に引き継ぎます。手順は `docs/gcp/design/secrets.md` の「関連するコードと手順」にある、Vault の初期化と復旧の手順。

`terraform_gcp_k8s_plan_refresh` が Helm release Secret を読む権限は、この root の
`ci-plan-rbac.tf`（namespace 単位の RBAC）だけで与えます。`terraform/global/gcp` 側に
IAM で足す必要はありません（project レベルの `container.secrets.*` は GKE の IAM ∪ RBAC
認可により namespace allowlist を無効化します）。

## 実行手順

backend の設定は環境変数で渡す。`-backend-config` に PAT を書くと
`.terraform/terraform.tfstate`（backend 設定のキャッシュ）に平文で残るが、環境変数なら残らない
（実測で確認）。`scripts/setup-gcp-test` の `tf_http_env` も同じ形。

```bash
STATE_URL="https://gitlab.com/api/v4/projects/<PROJECT_ID>/terraform/state/gcp-test-k8s"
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

infra state の参照先は入力変数 `tf_state_address` で渡す（backend の設定とは別物）。
トークンの `TF_VAR_tf_state_password` は**手元では渡さない**。`terraform_remote_state` の `config` は
state に平文で残るため、渡した PAT が `gcp-test-k8s` の state（版ごとに残る）に書かれる（実測）。
渡さなければ `password` は null になり、http backend の既定値として `TF_HTTP_PASSWORD` が使われる。

```bash
export TF_VAR_tf_state_address="https://gitlab.com/api/v4/projects/<PROJECT_ID>/terraform/state/gcp-test-infra"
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

> **state 名について**: `gcp-test-k8s` は初回 apply 済みで実在します（AWS の `aws-${ENVIRONMENT}-k8s`
> と同じ命名）。`.gitlab-ci.yml` は `GCP_TF_STATE_NAME_K8S: "gcp-${GCP_ENVIRONMENT}-k8s"` として
> この名前を参照する。
