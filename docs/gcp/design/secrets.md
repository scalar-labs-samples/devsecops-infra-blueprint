# シークレットの設計（GCP）

GCP 構成でシークレットをどこに置き、どう Pod と Terraform に渡し、Terraform の state に何を残さないかを説明する。対象は Vault、External Secrets Operator（ESO）、Terraform から Vault への認証、Cloud SQL のパスワードである。

## いまの構成

### 全体像

| 対象 | 置き場所 | 渡し方 |
|---|---|---|
| アプリのシークレット（ライセンス、DB ロールのパスワード、各種トークン） | Vault（KV v2、`secret/<環境>/<コンポーネント>`） | ESO の `ExternalSecret` が Kubernetes の Secret を作る |
| Terraform が Vault を操作するときの身元 | GCP のサービスアカウント（SA） | Vault の GCP auth method（`type = iam`） |
| Cloud SQL の管理者パスワード | Secret Manager | Terraform が ephemeral な値から生成し、write-only 属性で書く |

Vault は GKE 上に 1 台（standalone、file storage）で動き、Cloud KMS で auto-unseal する。Service は `ClusterIP` のままで、外部には公開しない。

### Vault から Pod へ: ESO のみ

Vault の値を Kubernetes に渡す経路は ESO だけである。Vault CSI Provider は使わず、chart の values で `csi.enabled: false` を明示している（`terraform/charts/vault/values.yaml`）。

- `modules/kubernetes/vault` が ClusterSecretStore `vault-backend` を作る。接続先はクラスタ内の `http://vault.vault.svc.cluster.local:8200`、認証は Kubernetes auth の `eso-role`（ESO の ServiceAccount だけが使える）である。
- 各モジュールの `ExternalSecret` は `creationPolicy: Owner` で Secret を所有し、`refreshInterval` は 1 時間を基本とする。Pod を入れ替えても Secret は消えない。
- ESO が読める Vault のパスは `modules/vault` の `eso_secret_components` に列挙したコンポーネント単位で、ポリシー `eso-policy` が `secret/data/<環境>/<コンポーネント>` の read だけを許す。`ExternalSecret` の `remoteRef.key` を足したら、このリストも更新する。
- Kong の DataPlane だけは、`kong-role`（namespace `kong` の ServiceAccount `kong-dataplane` に限る）で、Vault の特定パス `kong-oidc-grafana` を直接読む。ESO のストア経由にすると `session_secret` が同居するパスを広い範囲に見せることになるためである。

### ClusterSecretStore を参照できる namespace

ClusterSecretStore の `spec.conditions` は、`environments/gcp/test/kubernetes/main.tf` の `local.eso_allowed_namespaces` から作る。ExternalSecret を実際に置く namespace だけを列挙している。

`auth` / `kong` / `kubecost` / `monitoring` / `scalardb` / `scalardb-analytics`

モジュールの変数 `allowed_namespaces` は、空リストを渡すと `conditions` を出力しない（ESO の既定である全 namespace 開放になる）。GCP の構成は空を渡さない。

### Terraform から Vault への認証

Terraform の `vault` provider は、通常は GCP auth method で認証する。root token を使うのは初期化（bootstrap）のときだけで、`vault_bootstrap_token` が空でなければ token 認証に切り替わる。

Vault 側には `modules/gcp/vault-auth` が 3 つの role を作る。

| role | 束縛する SA | policy | 用途 |
|---|---|---|---|
| `gitlab-ci-<環境>` | apply 用 SA | 書き込みあり（`gitlab-ci-policy`） | main の apply |
| `gitlab-ci-plan-<環境>` | plan(refresh) 用 SA | 読み取りのみ（`gitlab-ci-plan-policy`） | main の refresh 付き plan |
| `operator-<環境>` | 踏み台専用 SA | `operator-policy` | 人が `vault kv put` するとき |

認証の流れは、以下のとおりである。

1. CI が GitLab の OIDC トークンを Workload Identity Federation で交換し、対象 SA を impersonate する。
2. `scripts/setup-gcp-test/vault-login-jwt.sh` が、その SA の権限で IAM Credentials API の `signJwt` を呼び、署名済み JWT を作る。`aud` は `https://vault/<role>` で、role 名はこのスクリプトが 1 か所で決め、`--role-only` で同じ値を `TF_VAR_vault_login_role` に渡す。
3. provider の `auth_login_gcp` に `jwt` と `role` を渡して login する。両方がそろわないと `auth_login_gcp` を出さず、弱い方の role に落ちる経路も作らない。

前提となる IAM は `environments/gcp/test/infra/main.tf` にある。Vault サーバーの GSA には、束縛した 3 つの SA それぞれに対して `roles/iam.serviceAccountViewer` を付ける（公開鍵を引いて JWT を検証するため）。3 つの SA には、自分自身への `roles/iam.serviceAccountTokenCreator` を付ける（`signJwt` を呼ぶため）。プロジェクト全体のロールは付けない。

### Vault API への到達経路

Vault は `ClusterIP` のままで、Terraform は `kubectl port-forward svc/vault -n vault 8200:8200` 越しに届く。refresh 付き plan と apply の 2 ジョブ（`.gcp_terraform_k8s_vault_base`）は、`gcloud container clusters get-credentials` で kubeconfig を取り、port-forward を張り、`/v1/sys/health` が 200 を返すまで最大 60 秒待つ。main 以外のブランチの plan は Vault に触らないので、軽い image のまま動く。

plan(refresh) 用 SA は IAM では port-forward の権限を持たない。そのため `ci-plan-rbac.tf` で、`vault` namespace に限った `pods/portforward` の Role を RBAC として与えている。手元からの apply も同じ port-forward を使うので、経路は CI と手元で 1 本である。

### Cloud SQL のパスワードを state に残さない

`modules/gcp/database` は、管理者パスワードを、以下の流れで扱う。

- `ephemeral "random_password"`（32 文字、記号なし）で生成する。ephemeral な値は state にも plan にも残らない。
- `google_sql_user.password_wo` に渡す。write-only 属性なので state に入らず、`password_wo_version` を上げたときだけ provider が送り直す。
- 同じ値を `google_secret_manager_secret_version.secret_data_wo` で Secret Manager に書く。版は `secret_data_wo_version` で、`password_wo_version` と同じ変数 `master_password_versions` から揃える。
- ローテーションは `master_password_versions` を 1 つ上げる。SA に読み取りを与えるのは `secret_readers` に列挙したメンバーだけで、GCP test は誰にも渡していない。人間は `roles/owner` 経由で読む。

アプリ用の DB ロール（`scalardb` など）は別である。パスワードは人が踏み台で生成して Vault に登録し（`put-vault-secrets.sh`）、同じ値で DB ロールを作る（`create-db-roles.sh`）。ESO がそれを Pod に同期する。

## なぜそうしたか

### Vault から Secret を作るのは ESO だけにした

Vault CSI は、`SecretProviderClass` を Pod がボリュームとしてマウントして初めて Secret を作る。レジストリ認証情報のように、Secret だけが要りマウントする Pod が無い用途では、Secret を保つためだけの Pod を常駐させることになる。ESO の `ExternalSecret` は Pod の有無と無関係に Secret を作り、`refreshInterval` ごとに再同期する。CSI の利点は Secret を作らずファイルで渡せることだけで、Secret を作る用途では要らない。

CSI を残すと、`vault-csi-provider` の DaemonSet（hostPath を使う）が全ノードに常駐する。使わないので chart で明示的に無効にした。

どちらの方式でも、環境変数で受け取った値はコンテナ起動時に 1 回だけ読まれる。Vault の値を更新したら Pod の再起動が要る点は変わらない。

### ClusterSecretStore を namespace で絞った

`conditions` を設定しないと、どの namespace の ExternalSecret からも ESO が許された Vault のパス全体が読める。ESO は多くの Secret を読める高権限のワークロードなので、ここを開けると境界がなくなる。そこで、ExternalSecret を置く namespace だけを列挙する。他の環境に合わせて「念のため」namespace を足すことはしない。最小権限が崩れるためである。

絞り込みを維持するには、ExternalSecret を足すたびに、`eso_secret_components`（Vault 側の許可パス）と `eso_allowed_namespaces`（参照できる namespace）の両方を更新する。更新漏れは plan も validate も通り、Pod が Secret を取れずに起動しないという形で初めて表に出る。検査で止めるのが望ましい。

### Terraform は GCP auth method で認証する

| 案 | 判断 |
|---|---|
| GCP auth method（`type = iam`） | 採用。長期トークンを持たず、クラウドの ID で Vault に入る形になる |
| bootstrap token を常用する | 退けた。root 相当の長期トークンが CI 変数や手元に残る。root token は初期設定後に revoke し、通常運用に使わない |
| Kubernetes auth を Terraform からも使う | 退けた。Terraform はクラスタ外で動き、ServiceAccount を持たないので成立しない |

束縛する SA は Runner VM の SA ではなく、WIF で impersonate される plan / apply 用の SA である。Terraform を実行する principal がそれだからである。

この方式には、3 つの設計上の判断が含まれる。

- **role を 2 つに分けた。** 1 つの role に plan と apply の両方の SA を入れると、plan 側も書き込み policy の token を取れる。全ブランチから impersonate できる plan SA が Vault に書ける経路になってしまう。Vault に触る plan は main 限定の plan(refresh) SA のジョブだけにし、その role には読み取り専用の policy だけを付けた。
- **署名済み JWT をスクリプトで作る。** provider の `auth_login_gcp` は、impersonation の ADC から JWT を作れない。使えるのは JWT の直接指定、SA の JSON 鍵ファイル、GCE メタデータ（VM 自身の SA）の 3 つだけである。鍵ファイルは長期の鍵になるので使わない。
- **踏み台は専用 SA にした。** `operator-<環境>` に束縛する SA を、デフォルトの Compute Engine SA（Editor 相当）にしない。ただし、踏み台の VM 内の操作は SSH した人ではなくその SA として認証されるため、IAP を許可されたメンバーは Vault の `operator-policy` を使えるという性質は残る。test では許容し、本番相当のデータを入れない。

root token は、初期化の手順の中で revoke するところまでを手順に含める（`../setup/test/vault.md`）。

### Vault へは port-forward で届く

| 案 | 判断 |
|---|---|
| port-forward + ClusterIP | 採用。手元と CI で経路が同じで、firewall の追加がいらない |
| NodePort | 退けた。VPC 内からしか届かず、手元の apply が届かない。ノードへの ingress の許可が要り、Kyverno の `restrict-service-type` の除外にも頼ることになる |
| Runner をクラスタ内で動かす | 退けた。Runner 基盤の作り直しになり、範囲が大きすぎる |

port-forward は GKE の API サーバー経由なので、コントロールプレーンに届かなくなると Vault にも同時に届かなくなる。ジョブ内のプロセス管理と失敗検知は自前で持つ（ヘルスチェックを 200 に限るのは、standalone の Vault では standby を正常として扱う理由がないため）。

### Cloud SQL のパスワードは ephemeral + write-only にした

GCP の Cloud SQL には、RDS のようにパスワードをクラウドが自動管理する機能がない。`sensitive = true` は表示を伏せるだけで、state にはパスワードが平文で残る。

| 案 | 判断 |
|---|---|
| ephemeral + write-only | 採用。state と plan にパスワードが残らず、Terraform だけで完結し、1 つのリソースを 1 つの適用者が管理する形を保てる |
| IAM 認証（automatic IAM database authentication） | 退けた。パスワード自体が不要になるが、SSL の強制、Workload Identity の配線、ScalarDB が JDBC のユーザー名・パスワードで接続する前提との整合が必要で、いまの構成では採れない |
| `null_resource` と `gcloud` で外部設定 | 退けた。Terraform と `gcloud` の 2 者が同じリソースを管理することになり、エラー時の状態が読めない |

受け入れた点は 3 つある。ephemeral な値は apply のたびに再生成される（`_wo_version` を変えない限り送られない）。`random` provider への依存が増える。パスワード自体はなくならない。

## 関連するコードと手順

- Vault と ClusterSecretStore: [`terraform/modules/kubernetes/vault/main.tf`](../../../terraform/modules/kubernetes/vault/main.tf)
- ESO: [`terraform/modules/kubernetes/external-secrets/main.tf`](../../../terraform/modules/kubernetes/external-secrets/main.tf)
- Vault の policy・Kubernetes auth role: [`terraform/modules/vault/main.tf`](../../../terraform/modules/vault/main.tf)
- GCP auth method の role: [`terraform/modules/gcp/vault-auth/main.tf`](../../../terraform/modules/gcp/vault-auth/main.tf)
- 参照できる namespace と呼び出し側: [`terraform/environments/gcp/test/kubernetes/main.tf`](../../../terraform/environments/gcp/test/kubernetes/main.tf)
- port-forward 用の RBAC: [`terraform/environments/gcp/test/kubernetes/ci-plan-rbac.tf`](../../../terraform/environments/gcp/test/kubernetes/ci-plan-rbac.tf)
- Vault 認証に要る IAM: [`terraform/environments/gcp/test/infra/main.tf`](../../../terraform/environments/gcp/test/infra/main.tf)
- JWT の発行: [`scripts/setup-gcp-test/vault-login-jwt.sh`](../../../scripts/setup-gcp-test/vault-login-jwt.sh)
- CI の Vault 到達と login: [`.gitlab-ci.yml`](../../../.gitlab-ci.yml)（`.gcp_terraform_k8s_vault_base`）
- Cloud SQL とパスワード: [`terraform/modules/gcp/database/main.tf`](../../../terraform/modules/gcp/database/main.tf)
- アプリ用 DB ロールと Vault への登録: [`scripts/setup-gcp-test/put-vault-secrets.sh`](../../../scripts/setup-gcp-test/put-vault-secrets.sh)、[`scripts/setup-gcp-test/create-db-roles.sh`](../../../scripts/setup-gcp-test/create-db-roles.sh)
- Vault の初期化と復旧の手順: [`../setup/test/vault.md`](../setup/test/vault.md)
- 構成全体: [`../architecture.md`](../architecture.md)
