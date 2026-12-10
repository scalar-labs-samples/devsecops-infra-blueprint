# CI/CD の設計（GCP）

GitLab CI から GCP の Terraform を plan・apply するときの、認証・権限・環境の分け方と、CI を動かす GitLab Runner の作り方を説明する。構成を変えるときに、何を守るためにそうなっているかを読み取れるようにすることが目的である。

## いまの構成

### 認証は WIF で、静的な鍵を持たない

CI ジョブは GitLab が発行する OIDC トークン（`aud` は `https://gitlab.com`）を、Workload Identity Federation（以下 WIF）で GCP のサービスアカウント（以下 SA）に交換する。`.gitlab-ci.yml` の `.gcp_terraform_base` が `external_account` 形式の資格情報 JSON をジョブ内で組み立て、Terraform と gcloud はそれを使って SA を impersonate する。JSON とトークンのファイルは `umask 077` で書き、`after_script` で消す。

WIF の Pool と Provider は `terraform/global/gcp` が作る。Provider の `attribute_condition` でこのリポジトリのプロジェクトパスに限定しているので、他のプロジェクトの CI からは交換できない。

### SA は 3 つに分かれている

| SA | 使うジョブ | impersonate できる範囲 | 権限 |
|---|---|---|---|
| plan | マージリクエストの plan、infra 層の plan | プロジェクトの全ブランチ（`attribute.project_path`） | 読み取りのみ。Kubernetes RBAC は持たない |
| plan(refresh) | main の plan（k8s 層のドリフト検出、infra 層の main の plan） | main ブランチだけ（`attribute.sub`） | plan と同じ IAM に加え、Kubernetes RBAC で許可した namespace の Helm release Secret を読める |
| apply | apply ジョブ、環境の停止・起動、スキーマのロード | main ブランチだけ（`attribute.sub`） | 書き込み |

どの SA を使うかは、シェルの分岐ではなくジョブの `variables:` で決める。`.gcp_terraform_base` の既定は最も弱い plan SA で、plan(refresh) と apply を使うジョブだけが `GCP_SERVICE_ACCOUNT` を上書きする。この変数を Settings の CI 変数や Run pipeline の変数で外から渡してはならない。GitLab の優先順位ではジョブの `variables:` より強く、plan と apply が同じ SA に潰れる。

k8s 層の plan は 2 ジョブに分かれる。マージリクエストの `terraform_gcp_k8s_plan` は plan SA で `-refresh=false` を付けて走る。main の `terraform_gcp_k8s_plan_refresh` は plan(refresh) SA で refresh を伴う plan を走らせ、コードに変更がなくても起きるドリフトを毎回見せる。後者は Vault にも到達し、`plan_refresh` 専用の Vault role で JWT ログインする。apply は別の role を使い、2 つの role の `bound_service_accounts` は重ならない。

### CI 変数と environment

WIF の接続先を決める CI 変数は 4 本ある（`GOOGLE_WORKLOAD_IDENTITY_PROVIDER`、`GOOGLE_PLAN_SERVICE_ACCOUNT`、`GOOGLE_PLAN_REFRESH_SERVICE_ACCOUNT`、`GOOGLE_APPLY_SERVICE_ACCOUNT`）。すべて Masked で、Protected は付けない。環境ごとに `gcp-<環境>-*`（例: `gcp-test-*`）の Environment scope で登録し、`*` では登録しない。

この 4 本を読むジョブは、すべて `environment:` を宣言する。名前は層と用途で分かれる。

| 用途 | environment の名前 | action | ジョブ |
|---|---|---|---|
| infra 層 | `gcp-${GCP_ENVIRONMENT}-infra` | plan は `prepare`、apply は省略 | `terraform_gcp_infra_plan` / `_apply` |
| k8s 層 | `gcp-${GCP_ENVIRONMENT}-k8s` | plan 2 本は `prepare`、apply は省略 | `terraform_gcp_k8s_plan` / `_plan_refresh` / `_apply` |
| 運用 | `gcp-${GCP_ENVIRONMENT}-ops` | `access` | `schema:load:gcp` / `env:stop:gcp` / `env:start:gcp` |

`prepare` と `access` はデプロイを記録しない。デプロイの記録と古いパイプラインの apply を防ぐ判定（outdated の判定）の対象は、apply の 2 本だけになる。validate の 2 本は `before_script: []` で認証を打ち消しており、4 本の変数を読まない。

`before_script` には実行時のガードがある。`GCP_RUNNER_TAG` が `gcp/${GCP_ENVIRONMENT}` と一致しないときと、WIF Provider または SA の変数が空のときは、原因を書いて即座に失敗する。`GCP_RUNNER_TAG` は `tags:` の変数展開が 1 段しか効かないため、`gcp/test` というリテラルで書いてある。別の環境のパイプラインは、`GCP_ENVIRONMENT` と `GCP_RUNNER_TAG` を同時に渡す。

### apply の安全装置

- apply は main でだけ出る手動ジョブで、`needs` は `infra_plan` → `infra_apply` → `k8s_apply` と連なる。層ごとに `resource_group` を持ち、同じ state への同時 apply を直列にする。
- apply の script は `scripts/ci/check-main-head.sh` から始まる。パイプラインのコミットが main の先頭でなければ止まる。古いパイプラインの apply を押すと、後から入った変更を destroy するためである。
- `terraform/global/gcp`（WIF・SA・カスタムロール）は CI から apply しない。ローカルで apply する。
- infra 層の Runner VM を置き換える変更も CI の apply では流せない。apply ジョブ自身が、置き換える対象の上で動くためである。

### 静的な検査

- `scripts/check-ci-plan-needs.sh` は、plan ステージの全ジョブが `needs:` を持つこと、apply ジョブが `environment:`（action は省略）と main 先頭の確認を持つこと、`.gcp_terraform_base` を継ぐ全ジョブが `environment:` を持つこと（apply 以外は `prepare` か `access`）を見る。免除は validate の 2 本を名前で指す。変異テストは `scripts/tests/check-ci-plan-needs.mutation.sh` にある。
- `scripts/verify-gcp-ci-variable-scope.sh` は GitLab API で 4 本の scope を読み取り、`*` が残っていないこと、scope が `gcp-<環境>-*` の形であること、親グループに同名の変数がないことを確かめる。

### Runner

CI の GCP ジョブは、Runner VM 上の自前 Runner（docker executor、タグ `self-hosted` と `gcp/test`）で動く。GKE のコントロールプレーンは VPC 内からしか届かないためである。VM は夜間と土日に止まる。ジョブのコンテナから metadata endpoint（169.254.169.254）へ届かないよう、Runner VM 側で `DOCKER-USER` チェインに REJECT を入れている。マージリクエストのブランチのコードを実行するジョブが、VM 自身の身元を奪えないようにするためである。

Runner の作成は構築スクリプトが行う。`scripts/setup-gcp-test.sh bootstrap-runner-token` が GitLab API（`POST /user/runners`）で Runner を作り、返ってきた `glrt-` トークンを Secret Manager に標準入力で格納する。トークンは画面にも引数にも変数にも出ない。作成・格納・失敗時の削除は 1 つの python3 プロセスの中で完結し、PAT はそのプロセスにだけ環境変数で渡る。格納に失敗すると、作った Runner を自身のトークンで削除してから止まる。

作成後は `verify-runner` が、置き場のトークンに対応する Runner（同じプロジェクト・description・タグの Runner のうち id が最大のもの）に、VM の作成時刻以降にできた `online` の manager があるかを、プロジェクトごとに確かめる。1 台の VM には、このリポジトリの Runner と、`extra_runners` に並べた相乗り Runner が載る。

## なぜそうしたか

### plan と apply で SA を分ける

plan は全ブランチから走るので、plan が書き込み権限を持つと、マージリクエストのブランチのコードから apply 相当の操作ができてしまう。そのため plan 用は読み取りだけにし、apply 用は WIF の条件で main に限る。単一の SA にする案は、この分離を捨てるので退けた。

切り替えは、ロールの種別を変数で渡してシェルで `if` 分岐する方式ではなく、`variables:` の上書きにした。分岐だとジョブ定義を読んだだけでは SA が分からず、値の組み立てがシェルの中に隠れる。上書きなら、ジョブ定義を読めば分かる。既定を最弱にしてあるのは、上書きが失われたときに、権限が昇格するのではなく失敗するほうへ倒すためである。

plan(refresh) を別の SA にした理由は、refresh には Helm release Secret の読み取りが要り、その権限を全ブランチから使える plan SA に持たせると、ブランチを push できる人が読める範囲になってしまうからである。そこで main 限定の SA を足し、権限はこの SA にだけ与えた。Secret の読み取りは IAM では与えない。GKE は IAM と Kubernetes RBAC の和で認可し、IAM は namespace で絞れないため、project 全体に `container.secrets.get` を付けると namespace の許可リストが意味を失う。RBAC 側だけで与え、許可する namespace を `ci-plan-rbac.tf` に列挙している。

WIF の属性マッピングで `google.subject` に GitLab の `sub` をそのまま渡さないのは、127 バイトの上限に収まらないからである。ブランチ名が長いとマージリクエストの plan がトークン交換で失敗する。`google.subject` は project の ID と ref から作り、認可は SA ごとの `principalSet`（plan は `attribute.project_path`、他の 2 つは `attribute.sub`）で決めている。

### CI 変数を environment scope で分ける

GCP は環境ごとに 1 プロジェクトなので、WIF Provider と SA が環境ごとに別の実体になる。`*` の単一値で登録すると、環境を足したときにそのジョブが別環境のプロジェクトの SA を掴む。

退けた案は、変数名に環境を含める（`GOOGLE_WORKLOAD_IDENTITY_PROVIDER_STAGING` など）方式である。参照側に環境ごとの分岐が要り、変数の数も環境数に比例して増え、protected environment が使えない。Environment scope を使えば、ジョブのスクリプトは環境に依らず同じで、GitLab の protected environment を apply に掛けられ、デプロイの履歴も環境ごとに残る。

代償は、`environment:` の無いジョブには変数が空で届くことである。宣言漏れは「設定したのに効かない」になる。これを実行時のガード（空のまま STS に行くと 400 だけが返り原因が読めない）と、静的な検査で塞いでいる。scope は完全一致の `gcp-test` ではなくワイルドカードの `gcp-test-*` にしている。完全一致では `gcp-test-infra` に届かない。protected environment は名前の完全一致で掛かるので、名前を足したら設定も足す。

plan に `action: prepare`、運用ジョブに `action: access` を付けるのは、plan や運用のジョブがデプロイとして記録され、apply の outdated の判定に混ざるのを避けるためである。apply の 2 本が環境名を層で分けているのも同じ理由で、infra と k8s の outdated を別々に判定する。

### Runner を API で作り、トークンを置き場へ直接入れる

人が GitLab の画面で Runner を作ってトークンを貼る方式は、Runner が増えるほど手作業が増える。タグは `glrt-` では後から変えられず、入力ミスと貼り忘れの機会も増える。API で作れば、タグを引数で渡せて入力ミスが起きず、トークンが人の目に触れない。API の部分はクラウドに依らないので `scripts/lib/gitlab-runner.sh` に 1 本だけ置いている。

Terraform の GitLab provider で作る案は退けた。トークンが Terraform の state に平文で残る（`sensitive` は表示を隠すだけである）。CI の apply にも GitLab の長期の PAT を持たせることになる。Runner の所有者が人から Terraform に移り、既存 Runner の import も要る。

細部の判断は以下のとおり。

- 手動モード（`RUNNER_TOKEN_MODE=manual`）は逃げ道として残す。自動から手動へは自動では切り替えない。権限不足で黙って手動に落ちると、自動化が効いていないことに気づけないためである。
- 古い Runner の削除は自動化しない。検査が「古い Runner」として id を挙げ、人が消す。
- 検査は `online` だけで判定しない。`online` は 2 時間以内の接触を指すので、VM を作り直した直後は前の VM の Runner も `online` に見える。manager の `contacted_at` も使わない。ジョブの来ない Runner では、健全でも数十分更新されないためである。
- Runner の作成には、構築する人が持つ PAT（`api` スコープ）を使う。作成専用のスコープに分けても、構築する人の権限は減らない。代わりに、その人が相乗り先を含む全プロジェクトで Maintainer である必要がある。足りないときは、Runner を 1 本も作る前に、足りないプロジェクトを全部並べて止まる。

## 関連するコードと手順

- [.gitlab-ci.yml](../../../.gitlab-ci.yml) — `.gcp_terraform_base`、`.gcp_terraform_*_base`、`terraform_gcp_*`、`schema:load:gcp`、`env:stop:gcp` / `env:start:gcp`
- [terraform/global/gcp/main.tf](../../../terraform/global/gcp/main.tf) — WIF の Pool と Provider、3 つの SA、`principalSet`
- [terraform/environments/gcp/test/kubernetes/ci-plan-rbac.tf](../../../terraform/environments/gcp/test/kubernetes/ci-plan-rbac.tf) — plan(refresh) SA の RBAC
- [terraform/modules/gcp/vault-auth/main.tf](../../../terraform/modules/gcp/vault-auth/main.tf) — Vault の GCP auth と role
- [scripts/check-ci-plan-needs.sh](../../../scripts/check-ci-plan-needs.sh)、[scripts/verify-gcp-ci-variable-scope.sh](../../../scripts/verify-gcp-ci-variable-scope.sh)、[scripts/ci/check-main-head.sh](../../../scripts/ci/check-main-head.sh)
- [terraform/modules/gcp/gitlab-runner/](../../../terraform/modules/gcp/gitlab-runner/) — Runner VM と startup-script
- [scripts/lib/gitlab-runner.sh](../../../scripts/lib/gitlab-runner.sh)、[scripts/lib/gitlab_runner.py](../../../scripts/lib/gitlab_runner.py)、[scripts/setup-gcp-test/bootstrap-runner-token.sh](../../../scripts/setup-gcp-test/bootstrap-runner-token.sh)、[scripts/setup-gcp-test/verify-runner.sh](../../../scripts/setup-gcp-test/verify-runner.sh)
- 手順書: [GitLab Runner の登録と復旧](../setup/test/gitlab-runner.md)、[Vault の初期化と復旧](../setup/test/vault.md)
