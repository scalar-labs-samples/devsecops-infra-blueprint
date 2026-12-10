# GKE への kubectl アクセスと踏み台（GCP Test）

> **対象環境**: GCP Test（`my-infra-test` / `my-infra-test-cluster` / `asia-northeast1`）
> STEP 1〜3 は macOS + Homebrew cask `gcloud-cli` で確認した。

---

## 目次

- [結論: 自組織のネットワークからなら踏み台は不要](#結論-自組織のネットワークからなら踏み台は不要)
- [前提条件](#前提条件)
- [初回だけやること](#初回だけやること)
  - [STEP 1: gcloud にログインする](#step-1-gcloud-にログインする)
  - [STEP 2: gke-gcloud-auth-plugin を PATH に通す](#step-2-gke-gcloud-auth-plugin-を-path-に通す)
  - [STEP 3: kubeconfig を取得する](#step-3-kubeconfig-を取得する)
  - [STEP 4: 疎通確認](#step-4-疎通確認)
- [毎回・定期的にやること](#毎回定期的にやること)
- [Terraform をローカルで apply する場合](#terraform-をローカルで-apply-する場合)
- [踏み台（bastion）](#踏み台bastion)
  - [踏み台に入れる人を増やす](#踏み台に入れる人を増やす)
  - [踏み台から Cloud SQL に管理者で接続する](#踏み台から-cloud-sql-に管理者で接続する)
- [トラブルシューティング](#トラブルシューティング)

---

## 結論: 自組織のネットワークからなら踏み台は不要

GCP Test の GKE は**コントロールプレーンが公開エンドポイントで、到達元を許可リストで絞っている**。自組織のネットワークのローカル PC から直接 `kubectl` が通る。

| | GCP Test |
|---|---|
| コントロールプレーン | **public + 許可リスト**（許可した IP + Cloud NAT の出口 IP） |
| ローカルから直接 kubectl | **○（自組織のネットワークからのみ）** |
| 認証 | **Google IAM** |

**社外ネットワークからは繋がらない。** 許可リストは `terraform/environments/gcp/test/infra/terraform.tfvars` の `master_authorized_networks`（許可した IP）に、`main.tf` が Cloud NAT の出口 IP を足したもの。`kubernetes_cluster.gcp_public_cidrs_access_enabled = false` で GCE の公開 IP からの到達も切っている。設定値と確認コマンドは [infra の README](../../../../terraform/environments/gcp/test/infra/README.md)「コントロールプレーン到達制御」にある。

公開エンドポイントを残しているのは、`enable_private_endpoint = true` にすると自組織のネットワークから直接 kubectl できず踏み台が必須になるため（設計判断）。`terraform/modules/gcp/kubernetes-cluster/main.tf` で `enable_private_endpoint = false` に固定している。踏み台を使わず DNS ベースエンドポイント + IAM で到達制御する案も、検討対象になっている。

ノードは private nodes（`kubernetes_cluster.enable_private_nodes = true`）で外部 IP を持たない。`kubectl get nodes -o wide` の EXTERNAL-IP は空になる。

**クラスター側にユーザーを登録する作業は不要。** GKE は Google IAM がそのまま RBAC に効くので、`my-infra-test` プロジェクトに対する IAM ロールがあれば通る。

---

## 前提条件

| 必要なもの | 確認コマンド | 無い場合 |
|---|---|---|
| `gcloud` | `gcloud version` | [公式インストール手順](https://cloud.google.com/sdk/docs/install)。macOS + Homebrew なら `brew install --cask gcloud-cli` |
| `kubectl` | `kubectl version --client` | `gcloud components install kubectl` でも入る |
| `my-infra-test` プロジェクトへの IAM ロール | STEP 4 で判明する | プロジェクト管理者に依頼（[トラブルシューティング](#required-containerclustersget-permission) 参照） |
| 自組織のネットワーク | — | 社外からは繋がらない（上記） |

`gke-gcloud-auth-plugin` も必要だが、STEP 2 で扱う。

---

## 初回だけやること

STEP 1〜4 は **PC 1台につき 1回**。以降は再実行不要。

### STEP 1: gcloud にログインする

```bash
gcloud auth login
```

ブラウザが開くので、自分の Google アカウントでログインする。

プロジェクトが未設定なら合わせて設定する:

```bash
gcloud config set project my-infra-test
```

### STEP 2: gke-gcloud-auth-plugin を PATH に通す

**Homebrew の cask (`gcloud-cli`) で gcloud を入れている場合、プラグインのバイナリは存在するのに PATH に無い**という状態になりやすい。まず確認する:

```bash
which gke-gcloud-auth-plugin
```

見つかった場合はこの STEP は不要。`not found` なら、`~/.zshrc` に SDK の PATH 設定を追加する:

```bash
echo 'source /opt/homebrew/share/google-cloud-sdk/path.zsh.inc' >> ~/.zshrc && exec zsh
```

`path.zsh.inc` が無い（＝コンポーネント自体が未インストール）場合はインストールする:

```bash
gcloud components install gke-gcloud-auth-plugin
```

> **なぜ必要か**: `get-credentials` が書き込む kubeconfig は、認証を `exec` で外部バイナリに委譲する。その command が `gke-gcloud-auth-plugin`（絶対パスではない）なので、PATH に無いと `kubectl` 実行時にだけ失敗する。`get-credentials` 自体は成功するので、STEP 3 まで進んでから初めて気づくことになる。

### STEP 3: kubeconfig を取得する

```bash
gcloud container clusters get-credentials my-infra-test-cluster --region asia-northeast1 --project my-infra-test
```

**`--zone` ではなく `--region`。** リージョナルクラスターなので `--zone` を指定すると見つからない。

コンテキスト名は `gke_my-infra-test_asia-northeast1_my-infra-test-cluster` として登録される。

### STEP 4: 疎通確認

```bash
kubectl get nodes -o wide
```

`Ready` のノードが 1〜2 台出れば成功。

| ノードプール | 台数 | 根拠（`terraform.tfvars`） |
|---|---|---|
| system | 1 台 | `system_node_count = 1` と `system_node_locations = ["asia-northeast1-b"]`（1 ゾーン固定なので total 1 台） |
| app | 0〜1 台（Spot） | `node_groups.app.total_min_node_count = 0` / `total_max_node_count = 1`（総数指定。gke-node-count-total） |

---

## 毎回・定期的にやること

| やること | 頻度 | きっかけ |
|---|---|---|
| `kubectl config use-context ...` | クラスターを跨ぐたび | 他のクラスターと同じ kubeconfig に同居しているため |
| `gcloud auth login` | 定期的（数時間〜数日） | 再認証を求められたとき |
| STEP 2〜3 | 不要 | PC 買い替え・kubeconfig 削除・クラスター再作成時のみ |

コンテキスト切り替え:

```bash
kubectl config use-context gke_my-infra-test_asia-northeast1_my-infra-test-cluster
```

`gcloud auth login` の再実行が必要になるのは、Google Workspace 側の Google Cloud セッション制御ポリシーで認証が時間切れになるため。**トークンが無いのではなく再認証を求められている**状態なので、エラーは `Reauthentication failed` になる。

---

## Terraform をローカルで apply する場合

**`gcloud auth login` とは別の認証（ADC）が必要。**

```bash
gcloud auth application-default login
```

`terraform/environments/gcp/test/kubernetes/providers.tf` は `data.google_client_config` のアクセストークンを kubernetes / helm / kubectl プロバイダーに渡す方式で、この token は ADC から取得される。`gcloud auth login` だけ済ませて apply すると認証エラーになる。

この方式のおかげで、Terraform のプロバイダーは `gke-gcloud-auth-plugin` も kubeconfig も必要としない。`local-exec` で生の `kubectl` を叩くモジュール（kyverno / gateway-api-crds / external-secrets / vault ほか）が使う kubeconfig も、同じ root の `terraform_data.kubeconfig` が apply のたびに `/tmp/infra-gcp-test.kubeconfig` へ書き出すので、手で用意する必要はない。

ローカル apply でも自組織のネットワークが要る（コントロールプレーンの許可リストは同じ）。

---

## 踏み台（bastion）

GCP Test にも踏み台 VM（`my-infra-test-bastion`）があるが、**kubectl 用ではない**。用途は次の 3 つ。

| 用途 | 踏み台が要る理由 | 手順 |
|---|---|---|
| Cloud SQL への管理者接続 | Cloud SQL は `ipv4_enabled = false` で VPC 内の PSC アドレスしか持たない | [下記](#踏み台から-cloud-sql-に管理者で接続する) |
| GitLab Runner VM への SSH | Runner VM は IAP の SSH 許可の対象外で、踏み台からの 2 ホップになる | [gitlab-runner.md「VM に SSH する」](gitlab-runner.md#vm-に-ssh-する) |
| Vault に operator としてログインする | Vault の operator ロール（`modules/gcp/vault-auth` の `vault_gcp_auth_backend_role.operator`）は `bound_service_accounts` が踏み台の SA だけ | `scripts/setup-gcp-test.sh put-vault-secrets` の案内 |

実装（`terraform/modules/gcp/network/main.tf`）で押さえておく点:

- 外部 IP なし。**IAP TCP フォワーディング経由の SSH のみ**（firewall は `35.235.240.0/20` → タグ `bastion` の 22/tcp だけ）。
- SSH できるのは tfvars の `iap_members` だけ。付与するのは 3 点（踏み台 VM への `roles/iap.tunnelResourceAccessor`、プロジェクトの `roles/compute.osLogin`、踏み台 SA への `roles/iam.serviceAccountUser`）。
- **踏み台に `kubectl` / `gke-gcloud-auth-plugin` / `psql` は入っていない**（startup-script が無い）。
- 踏み台上のコマンドは SSH した人ではなく**踏み台専用 SA（`my-infra-test-bastion@my-infra-test.iam.gserviceaccount.com`）として認証される**。この SA に付けているのは `roles/container.developer`（プロジェクト）と、自分自身への `roles/iam.serviceAccountTokenCreator`（Vault の GCP auth で自 SA に signJwt するため。`terraform/environments/gcp/test/infra/main.tf` の `google_service_account_iam_member.vault_gcp_auth_token_creator`）。`roles/container.developer` は**クラスター内の全 namespace の Secret の読み取りを含む**。つまり `iap_members` に入れる = クラスター内の全 Secret を読める権限を渡すことになる。

```bash
# 踏み台に入る
gcloud compute ssh my-infra-test-bastion --tunnel-through-iap \
  --project=my-infra-test --zone=asia-northeast1-a
```

### 踏み台に入れる人を増やす

`iap_members` には `group:infra-operators@example.com` を 1 つだけ入れている。**メンバーの増減は Google Workspace 側で行い、Terraform の差分にはしない。** グループの管理者は Google 管理コンソール（<https://admin.google.com/> の「グループ」）で確認・依頼する。

`gcloud identity groups memberships list` は Cloud Identity API を有効にしたプロジェクトから叩く必要がある。`my-infra-test` は有効化する API（infra 層 `main.tf` の `required_apis`）に Cloud Identity API を含めていないので、このプロジェクトからは使えない。管理コンソールで確認する。

グループに入っていない人は踏み台に入れない = Cloud SQL に管理者で接続できない。**`iap_members` を個人の `user:` に戻して回避しないこと。** 緊急時の経路がその 1 名の在籍に依存するため、group で持っている。

### 踏み台から Cloud SQL に管理者で接続する

**管理者パスワードは踏み台の中では取り出せない。** 踏み台 SA は Secret Manager の読み取り権限（`secretmanager.versions.access`）を持たないため、踏み台で `gcloud secrets versions access` を打つと `PERMISSION_DENIED` になる。手元で取り出して標準入力で渡す。

初回だけ、踏み台に `psql` を入れる。

```bash
# 踏み台の中で
sudo apt-get update && sudo apt-get install -y postgresql-client
```

接続先は PSC のコンシューマアドレスで、infra 層の `platform_secrets` output の `database_endpoints` にある。手元で次を実行する（`app-db` の例）。
`terraform output` は infra root の state を読むので、先に `TF_HTTP_*` を `gcp-test-infra` に向けて（state を手で切り替えない）`terraform -chdir=terraform/environments/gcp/test/infra init` しておく。

```bash
IP="$(terraform -chdir=terraform/environments/gcp/test/infra output -json platform_secrets \
  | jq -r '.database_endpoints["app-db"]')"

gcloud secrets versions access latest \
  --secret=my-infra-test-app-db-master-password --project=my-infra-test \
| gcloud compute ssh my-infra-test-bastion --tunnel-through-iap \
    --zone=asia-northeast1-a --project=my-infra-test \
    --command="IFS= read -r P || true; PGPASSWORD=\"\$P\" psql -h ${IP} -U dbadmin -d infra -c 'select current_user;'"
```

- 管理者ユーザーは `dbadmin`、データベースは `infra`（`modules/gcp/database` の `master_username` / `database_name` の既定値）。
- Secret の値は末尾に改行が無いので `read` は非 0 で返る。`|| true` はそのため。
- サーバー証明書まで検証する接続（`sslmode=verify-ca`）は `scripts/setup-gcp-test.sh create-db-roles` の案内が同じ経路で行っている。

踏み台の中から直接読めるようにしたい場合は、infra 層 `main.tf` の `module "database"` の `secret_readers` に踏み台の SA を足す。

---

## トラブルシューティング

### `Reauthentication failed. cannot prompt during non-interactive execution`

セッションが時間切れ。`gcloud auth login` をやり直す。

### `credential plugin "gke-gcloud-auth-plugin" not found` / `exec: executable gke-gcloud-auth-plugin not found`

STEP 2 の PATH 設定が漏れている。`which gke-gcloud-auth-plugin` で確認する。

`gcloud components list --filter="id:gke-gcloud-auth-plugin"` で `Installed` と出るのに `which` が失敗する場合は、インストール済みだが PATH に無いだけ。

### `kubectl` がタイムアウトする

社外ネットワークから繋いでいる。コントロールプレーンの許可リストに入っているのは許可した IP と Cloud NAT の出口 IP だけ。自組織の出口 IP が変わった場合は tfvars の `master_authorized_networks` を直す必要がある。

### `kubectl` が別のクラスターを向いている

```bash
kubectl config current-context
```

他のクラスターのコンテキストと同居していると、意図しないクラスターを操作することがある。今どこを向いているかを確認する。

### `NotFound: No cluster named 'my-infra-test-cluster'`

`--zone` を指定していないか確認する。リージョナルクラスターなので `--region asia-northeast1` が正しい。

### `Required "container.clusters.get" permission`

`my-infra-test` プロジェクトに対する IAM ロールが不足している。プロジェクト管理者に付与を依頼する。

---

## 関連ドキュメント

- [GitLab Runner の登録と復旧（GCP Test）](gitlab-runner.md)
- [Vault の初期化と復旧（GCP Test）](vault.md)
