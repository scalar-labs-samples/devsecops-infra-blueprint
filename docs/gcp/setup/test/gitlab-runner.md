# GitLab Runner の登録と復旧（GCP Test）

> **対象環境**: GCP Test（`my-infra-test` / Runner VM `my-infra-test-gitlab-runner` / `asia-northeast1-a`）
>
Runner VM は夜間と土日に止まる（平日 8:30〜22:00 だけ動く。時刻は infra 層の `instance_schedule`）。

1 台の Runner VM に、このリポジトリの Runner（primary）と、`terraform.tfvars` の `gitlab_runner.extra_runners` に並べた相乗り Runner（現在は別プロジェクトの 1 本）が載っている。

| 何を | 誰が |
|---|---|
| Runner VM と、トークンを入れる Secret Manager の**入れ物** | infra 層の `terraform apply` |
| GitLab 上の Runner と、トークンの**中身** | 構築スクリプト `scripts/setup-gcp-test.sh bootstrap-runner-token`。GitLab API（`POST /user/runners`）で Runner を作り、返ってきた `glrt-` トークンを画面にも変数にも出さずに Secret へ入れる |
| Runner の登録（`gitlab-runner register`） | VM の startup-script。起動のたびに全 Secret からトークンを読み、未登録の Runner だけを登録する |

設計の理由は [runner-creation-via-gitlab-api](../../design/ci.md) と runner-project-mapping-in-tfvars。

---

## 目次

- [構築スクリプトで登録する](#構築スクリプトで登録する)
- [相乗り Runner を足す](#相乗り-runner-を足す)
- [手で登録する（手動モード）](#手で登録する手動モード)
- [トークンを入れ替える](#トークンを入れ替える)
- [古い Runner を片付ける](#古い-runner-を片付ける)
- [Runner 障害時の復旧](#runner-障害時の復旧)
  - [startup-script のログを見る](#startup-script-のログを見る)
  - [VM に SSH する](#vm-に-ssh-する)
  - [VM を作り直す](#vm-を作り直す)

---

## 構築スクリプトで登録する

初回構築・環境の作り直し・相乗りの追加のどれも、`scripts/setup-gcp-test.sh` の次の 3 ステップで済む。手順と前提（環境変数・権限）は `scripts/setup-gcp-test.sh` の冒頭のコメントにある。

| ステップ | やること |
|---|---|
| `bootstrap-runner-token` | primary と `extra_runners` の全部について、Secret に有効なバージョンがあるかを見る。無いものだけ、Secret の入れ物を `-target` で先に作り、GitLab API で Runner を作ってトークンを入れる。VM より先にトークンが入るので、新しい VM は初回起動で登録でき、再起動が要らない。2 回目以降は何も作らない |
| `apply-infra` | infra 層の apply。ここで Runner VM が作られる |
| `verify-runner` | **プロジェクトごとに**、Secret のトークンに対応する Runner に、今の VM が登録した `online` の manager があることを確認する。1 プロジェクトでも欠ければ失敗する。落ちたら VM のシリアルコンソールから原因行を出す |

**前提（`bootstrap-runner-token` で Runner を作るとき）**

- 環境変数 `TF_HTTP_PASSWORD` の PAT が `api` スコープを持つ（`create_runner` だけでは作成の後の読み取りで落ちるので、事前検査で止まる）。state backend に使っているものと同じでよい。相乗り先での Maintainer を backend 用の PAT に持たせたくないときは、Runner 用の PAT を `GITLAB_RUNNER_PAT` で分けられる
- その PAT の持ち主が、**Runner を作る全プロジェクト**（このリポジトリと、`extra_runners` の相乗り先）で Maintainer 以上
- 足りないときは、Runner を 1 本も作る前に、足りないプロジェクトを全部並べて止まる。権限を直す（手動モードでも同じ検査が走るので、手動モードは権限不足の逃げ道にならない）

作られる Runner は、全部同じ description とタグになる（description: `gcp-test` / タグ: `self-hosted`, `gcp/test` / untagged は拾わない）。値は `scripts/setup-gcp-test/lib/config.sh` の `RUNNER_DESCRIPTION` と `RUNNER_TAGS` で、`verify-runner` が照合する値と同じ出どころ。

**`verify-runner` が待たずに止まるとき**

| 表示 | 意味 | やること |
|---|---|---|
| `Runner VM（...）を読めませんでした` | VM が無い（または gcloud の認証切れ） | `apply-infra` を先に流す |
| `Runner VM は TERMINATED です（夜間停止中を含む）` | VM が止まっている | VM を起動してから流し直す |
| `Runner VM に新しい token を反映する` | VM が最後に起動した後に、トークンが入った Secret がある（相乗りを足した直後など）。startup-script は起動時にしかトークンを読まないので、待っても登録されない | VM を停止 → 起動する（コマンドは表示される）。`reset` は実行中のジョブを落とすので使わない |
| `GitLab API が待っても直らない失敗を返しました: … HTTP 401`（または 403） | PAT が失効している、またはそのプロジェクトで Maintainer 以上でない | `TF_HTTP_PASSWORD`（分けているなら `GITLAB_RUNNER_PAT`）の PAT と、表示されたプロジェクト ID での権限を確かめる |
| `Runner id … が paused です` | 対応する Runner が GitLab で一時停止されている。paused の Runner はジョブを取らず、待っても直らない | GitLab の Settings > CI/CD > Runners で一時停止を解除してから流し直す |

---

## 相乗り Runner を足す

1. `terraform/environments/gcp/test/infra/terraform.tfvars` の `gitlab_runner.extra_runners` に 1 行足す。プロジェクトはパスではなく数値 ID で書く（パスはグループの移動で変わる）。

   ```hcl
   extra_runners = [
     { token_store = "other-project-gcp-test-runner-token", gitlab_project_id = 11111111 }, # other-project
     { token_store = "<アプリ>-gcp-test-runner-token", gitlab_project_id = <数値 ID> },   # <アプリ>
   ]
   ```

   `token_store` は空にできず、重複できない。`gitlab_project_id` も重複できない（1 つの環境に同じプロジェクトの Runner は 1 本まで）。primary のプロジェクト（このリポジトリ）とも重複できない。

2. マージする（infra の apply で Secret の入れ物が作られる。先に入れ物が無くても、次の手順が `-target` で作る）。
3. `./scripts/setup-gcp-test.sh bootstrap-runner-token` を流す。足した 1 本だけ Runner が作られ、Secret に入る。
4. `./scripts/setup-gcp-test.sh verify-runner` を流す。VM が既に動いているので「Runner VM に新しい token を反映する」で止まる。表示どおり VM を停止 → 起動し、もう一度 `verify-runner` を流して成功を確かめる。

**並列数は稼働 Runner の本数で按分される。** `concurrent_jobs`（現在 4）を Runner の本数で割った値（現在 `4 ÷ 2 = 2`、下限 1）が各 Runner の `limit` になる。1 本足すたびに このリポジトリ自身の実効並列も下がる。startup-script が起動のたびに `config.toml` へ書き戻すので、**`terraform apply` だけでは反映されず、停止 → 起動が要る**。効いているかは Runner VM 上で確かめる（SSH の方法は[VM に SSH する](#vm-に-ssh-する)）。

```bash
# Runner VM 上で。登録済み Runner の本数と一致すること
sudo grep -c '^  limit = ' /etc/gitlab-runner/config.toml
```

`config.toml` は `root:gitlab-runner` の `640` なので `sudo` が要る。

相乗りを外すときは `extra_runners` から行を消す。apply で Secret の入れ物（とバージョン）が消える。GitLab 上の Runner は残るので、相乗り先の Runners 画面で消す。

---

## 手で登録する（手動モード）

API での Runner の作成が使えないとき（GitLab 側の不具合など）の逃げ道。スクリプトが自動で手動に切り替えることはない。
**PAT の権限不足の逃げ道にはならない**: 作った後の `verify-runner` はどちらのモードでも同じ PAT で GitLab を読み、相乗り先すべてで Maintainer を要る。そのため、手動モードでも人が画面で作業する前に PAT の権限を検査し、足りなければ止まる。

```bash
RUNNER_TOKEN_MODE=manual ./scripts/setup-gcp-test.sh bootstrap-runner-token
```

スクリプトは未登録の Secret ごとに止まり、次を表示する。GitLab の画面で表示どおりに作り、`glrt-` トークンを貼り付ける（エコーされない。Secret には標準入力で渡る）。

| 項目 | 値 |
|---|---|
| どのプロジェクトで作るか | 表示されたプロジェクト（相乗り分は相乗り先のプロジェクト）の Settings > CI/CD > Runners > New project runner |
| Tags | `self-hosted`, `gcp/test`（両方） |
| Description | `gcp-test` |
| Run untagged jobs | OFF |

- **タグは `glrt-` トークンでは後から変えられない。** 片方だけで作ったら Runner を作り直す。`.gitlab-ci.yml` の GCP の plan / apply ジョブはこの 2 つのタグを両方要求するため、片方が欠けると 1 本も流れない。
- **description とタグを表示と違えて作らない。** `verify-runner` は「同じプロジェクト・description・タグの Runner のうち id がいちばん大きいもの」を Secret のトークンに対応する Runner とみなす。違えて作ると新しい Runner が照合から外れ、前の Runner を見続ける。

貼り付けた後の流れ（停止 → 起動・`verify-runner`）は[構築スクリプトで登録する](#構築スクリプトで登録する)と同じ。

---

## トークンを入れ替える

漏洩などでトークンを入れ替えるとき。新しい Runner を作り、前の Runner を消す。

1. Secret の有効なバージョンを全部無効化する（`bootstrap-runner-token` は有効なバージョンがあれば何もしないため）。Secret 名は primary なら `terraform output -raw gitlab_runner_token_secret_id`、相乗りなら `extra_runners` の `token_store`。

   ```bash
   gcloud secrets versions list "$SECRET_ID" --project=my-infra-test --filter="state=ENABLED"
   ```

   ```bash
   gcloud secrets versions disable <バージョン番号> --secret="$SECRET_ID" --project=my-infra-test
   ```

2. `./scripts/setup-gcp-test.sh bootstrap-runner-token` で新しい Runner を作ってトークンを入れる。
3. `./scripts/setup-gcp-test.sh verify-runner` が「Runner VM に新しい token を反映する」で止まるので、表示どおり VM を停止 → 起動し、`verify-runner` を流し直して成功を確かめる。
4. `verify-runner` が前の Runner を「古い Runner」として表示する。[古い Runner を片付ける](#古い-runner-を片付ける)で消す。

GitLab の画面で既存の Runner のトークンを reset した場合は、Runner の id が変わらない。新しいトークンを手動モードの手順と同じく標準入力で Secret に入れ、停止 → 起動する。reset された古いトークンの登録は、同じ起動で startup-script が走らせる `gitlab-runner verify --delete` が `config.toml` から消す。

---

## 古い Runner を片付ける

`verify-runner` が成功したとき、同じプロジェクト・description・タグで、Secret のトークンに対応しない Runner を「古い Runner」として id で表示する（環境を作り直した後の前の VM の Runner、トークンを入れ替える前の Runner など）。スクリプトは消さない。

- GitLab の該当プロジェクトの Settings > CI/CD > Runners で消す。
- 同じ VM で前の Runner のトークンが `config.toml` に残っている場合、前の Runner を GitLab から消した後の次の起動で、startup-script の `gitlab-runner verify --delete` が `config.toml` から消す。それまでは新旧 2 本が同じ VM で動き、`limit` が 2 本分効く。
- `verify-runner` が失敗したときは古い Runner の一覧を出さない（健全な Runner を古いと言わないため）。代わりに、対応するとみなした Runner の id と「今の VM の manager が無い」ことを出す。その Runner が Secret のトークンでないなら（作成と削除の両方に失敗して残った Runner など）、GitLab から消してから流し直す。

---

## Runner 障害時の復旧

**この Runner が止まると GCP の plan / apply ジョブは全部止まる**（ジョブが `self-hosted` + `gcp/test` を要求するため）。相乗り先（other-project）の GCP 向けジョブも止まる。

### startup-script のログを見る

まずシリアルコンソールを見る。SSH は要らない。startup-script は失敗したとき、直し方（編集する tfvars のキー・停止 → 起動のコマンド）を `ERROR:` / `WARN:` の行に書いている。`verify-runner` が失敗したときは、これを自動で出す。

```bash
gcloud compute instances get-serial-port-output my-infra-test-gitlab-runner \
  --zone=asia-northeast1-a --project=my-infra-test | tail -50
```

`INFO: could not read a token from secret ...` はトークン未登録を意味する。`./scripts/setup-gcp-test.sh bootstrap-runner-token` から流す。

### VM に SSH する

Runner VM は外部 IP を持たず、IAP の SSH 許可（firewall `my-infra-test-fw-iap-ssh`）も踏み台のタグにしか向いていない。**踏み台を経由する 2 ホップになる。** 踏み台への入り方と、入れる人の条件は [kubectl-access.md「踏み台（bastion）」](kubectl-access.md#踏み台bastion)を参照。

```bash
# 手元から踏み台へ
gcloud compute ssh my-infra-test-bastion --tunnel-through-iap \
  --project=my-infra-test --zone=asia-northeast1-a

# 踏み台から Runner VM へ
gcloud compute ssh my-infra-test-gitlab-runner \
  --project=my-infra-test --zone=asia-northeast1-a
```

> 2 ホップ目の `gcloud` は踏み台の SA（`roles/container.developer` と、自分自身への `roles/iam.serviceAccountTokenCreator`）として動く。この権限で `gcloud compute ssh` が通るかは未確認。通らない場合は踏み台上で自分のアカウントに `gcloud auth login` してから打つ。ネットワークは VPC 内部の firewall（`my-infra-test-fw-internal`）が private サブネットからの TCP を許可しているので届く。

### VM を作り直す

**CI の `terraform_gcp_infra_apply` では作り直せない。** このジョブ自身がこの Runner の上で動くため、置き換えの途中で自分の実行基盤を消す。手元から apply する。

```bash
# backend は infra README「実行手順」の TF_HTTP_* を export しておく
GOOGLE_IMPERSONATE_SERVICE_ACCOUNT=infra-terraform-apply@my-infra-test.iam.gserviceaccount.com \
  terraform -chdir=terraform/environments/gcp/test/infra apply \
  -replace=module.gitlab_runner.google_compute_instance.gitlab_runner
```

- CI の apply 用 SA を impersonate するのは、Runner の SA に対する `actAs` をこの SA にしか渡していないため（`modules/gcp/gitlab-runner` の `instance_creator_members`）。impersonate できるのは `terraform/global/gcp` の `terraform_appliers` に入っている人。
- 新しい VM は初回起動で Secret からトークンを読んで登録する。トークンの再登録は要らない。
- 終わったら `./scripts/setup-gcp-test.sh verify-runner` で確認する。前の VM の manager は数えないので、新しい VM が全プロジェクトで登録できたかが分かる。
