# 基盤の設計（GCP）

GKE と Cloud SQL を載せる基盤の構成と、その理由を説明する。対象は、Cloud SQL の接続方式（Private Service Connect）、Terraform の state の分け方、消すと元に戻せないリソースを守る `prevent_destroy` である。

## いまの構成

### ネットワークと GKE

- 1 つの Google Cloud プロジェクトに環境を 1 つ作る。プロジェクトが環境の境界である。
- VPC はカスタムモードで、サブネットは 2 つ持つ。`private` サブネットに GKE のノード・踏み台・Runner VM を置き、`data` サブネットには Cloud SQL への PSC エンドポイントだけを置く。外向き通信は Cloud Router と、静的 IP を固定した Cloud NAT に集める。
- GKE は Standard のリージョナルクラスターで、Dataplane V2、Workload Identity、専用のノード SA を使う。ノードは外部 IP を持たない（private nodes）。コントロールプレーンへの到達元は、tfvars の許可リストと NAT の出口 IP に限る。
- ノードプールは 2 つある。`system` は On-Demand で、`app` は Spot でオートスケールする。リリースチャンネルは STABLE で、パッチ版は自動、マイナー版は自動では上がらず人が上げる。

### Cloud SQL は PSC 単独で接続する

- `modules/gcp/database` の Cloud SQL インスタンスは `ipv4_enabled = false` で、`private_network` を持たず、`psc_config`（`psc_enabled = true`、`allowed_consumer_projects` は自プロジェクトのみ）だけで公開する。VPC ピアリングは使わない。
- database モジュールは、インスタンスごとの `psc_service_attachment_link` を output として返す。network モジュールがそれを受け取り、`data` サブネットの内部アドレス（`google_compute_address`）と、サービスアタッチメントを target にした `google_compute_forwarding_rule` をインスタンスごとに作る。コンシューマ側は 1 インスタンス 1 エンドポイントである。
- アプリが接続する先は、この内部アドレスである。環境の root は、アドレスを `platform_secrets.database_endpoints` に、`data` サブネットの CIDR を `platform.network.database_egress_cidrs` に載せ、kubernetes 層へ渡す。後者は NetworkPolicy の DB 向け egress の宛先に使う。
- Cloud SQL インスタンス自身は VPC 内の IP を持たない。管理者として接続する経路は、IAP 経由の踏み台だけである。
- PSC 接続が `ACCEPTED` でないときは、`check` ブロックが警告を出す。plan は止めない。

### Terraform の state は 3 層に分ける

| 層 | 場所 | state 名 | apply する者 |
|---|---|---|---|
| global | `terraform/global/gcp` | `global-gcp-<別名>` | 人が手元で apply する（CI は apply しない） |
| infra | `terraform/environments/gcp/<環境>/infra` | `gcp-<環境>-infra` | CI（main のみ） |
| kubernetes | `terraform/environments/gcp/<環境>/kubernetes` | `gcp-<環境>-k8s` | CI（main のみ） |

- backend は GitLab の Terraform state（HTTP）である。kubernetes 層は `terraform_remote_state` で infra 層の output（`platform` 契約）を読むので、infra を先に apply する。
- global 層は、GitLab CI が GCP を信頼するための Workload Identity Pool・Provider と、plan 用・apply 用などの CI サービスアカウント、人間向けの IAM を持つ。
- global 層の別名は `terraform/global/gcp/envs/<別名>.tfvars` のファイル名から決まる。`test.tfvars` なら state は `global-gcp-test` になる。`terraform.tfvars` は置かず、`project_id` に default も付けていないので、`-var-file` の付け忘れは plan の前に落ちる。
- `scripts/setup-gcp-test/bootstrap-global.sh` は apply の前に 2 つを確かめる。`envs/*.tfvars` の `project_id` が互いに異なること、そして次節の `prevent_destroy` が全リソースを覆っていることである。
- CI の認証用変数 4 本は、環境ごとの environment scope（`gcp-<環境>-*`）で登録する。`*` では登録しない。

### 消せないものに `prevent_destroy` を付ける

- global 層では、Workload Identity Pool、Provider、CI 用サービスアカウント 3 つ、カスタムロール 2 つに `prevent_destroy = true` を付けている。
- infra 層でも、Kong 公開ドメインの Cloud DNS ゾーンと、Vault の unseal 鍵用のカスタムロールに付けている。
- GKE クラスター、Cloud SQL、ネットワークの各モジュールは `prevent_destroy = false` である。再作成できる前提で、削除保護は `deletion_protection` 変数で環境ごとに選ぶ。test は false である。
- 手元の apply には、これとは別に destroy ゲートがある。`tf_plan_and_apply` は plan に delete が 1 件でもあれば apply せずに止まる。

## なぜそうしたか

### state の境界は CI 用 ID が一意になる単位に合わせる

global 層の state は、CI 用 ID（OIDC プロバイダと plan / apply のプリンシパル）が一意になる単位で分ける。GCP では Workload Identity Pool とサービスアカウントがプロジェクトに属し、プロジェクトが環境なので、環境ごとに 1 本の state になる。

境界を環境より粗くすると、2 つ目の環境で同じ state が上書きされる。`project_id` を差し替えて apply すると、既存環境の Pool と CI 用サービスアカウントが destroy → create の対象になる。Pool は削除後 30 日間 ID が予約され、同じ ID では作り直せない。`gitlab-ci` という ID はコードに固定しているので、`project_id` を戻して再 apply しても create が通らない。

規則は「環境ごとに分ける」ではなく「CI 用 ID が一意になる単位で分ける」であり、GCP ではそれがたまたま環境に一致する。CI 用 ID を複数の環境で共有する構成なら、境界の単位も変わる。

### 名前は tfvars のファイル名から作る

名前の出どころを 1 か所にするため、別名を `envs/<別名>.tfvars` のファイル名だけに持たせた。変数の値と state 名が同じ文字列から出るので、`1 tfvars = 1 境界 = 1 state` が構造として成り立つ。境界が増えたら、tfvars を 1 本足せばよい。規則もスクリプトも変えずに済む。

退けた案は 2 つある。

- **`global-<cloud>-<project_id>`**: プロジェクトの概念を持たないクラウドに適用できず、規則がクラウドごとに割れる。
- **`<cloud>-<env>-global`**: infra・kubernetes 層の語順とは揃うが、同じ規則を他クラウドに広げたとき、すでにある state の改名を強いる。得るものが語順の一致だけなので割に合わない。

`terraform.tfvars` を残して `-var-file` を足す形も退けた。Terraform は `terraform.tfvars` を自動で読むので、`-var-file` を付け忘れると別環境の値が黙って通る。ファイルを置かなければ、付け忘れは必ずエラーになる。

別名を env 名や `project_id` そのものにしなかったのは、1 つの環境が複数プロジェクトに分かれたときに破綻させないためである。そのときは tfvars を 2 本置けばよい。ただし、新しい境界の tfvars に `terraform_operators` / `terraform_appliers` を無検討で写してはいけない。apply 用のサービスアカウントは実質何でもできるので、誰が impersonate できるかを決め直す。

### global 層は CI から apply しない

apply 用サービスアカウントは `roles/resourcemanager.projectIamAdmin` を持つ。global 層を CI から apply できると、CI が自分に権限を足せる。だから人が手元で apply し、CI は validate だけを行う。ドリフトを検出する経路が無い層なので、事故は apply の手前で止める必要がある。

### `prevent_destroy` と destroy ゲートを両方置く

2 つは守る経路が違う。destroy ゲートは、スクリプト経由の apply を plan の中身を読んで止めるだけで、素の `terraform apply` は通す。global 層は手元で直接実行するのが通常なので、それだけでは足りない。`prevent_destroy` は経路を問わず plan 自体を失敗させる。逆に `prevent_destroy` だけにすると、付け忘れた新しいリソースが守られない。そこで `bootstrap-global.sh` が、`main.tf` の全リソースについて「`prevent_destroy` が付いている」か「消してもすぐ作り直せる型の許可リストにある」かを apply の前に走査する。許可リストは `common.sh` の `GLOBAL_RECREATABLE_TYPES` である。

「ID が予約される型の一覧」と照合する向きにはしなかった。一覧に無い型が足されたとき、検査が黙って対象外にするためである。許可リスト側には作り直しが自明な型だけを置く。

カスタムロールは削除後 44 日間 ID が予約される。サービスアカウントは作り直すと別の identity になり、global 層の外で付けた権限（他の binding や GKE の RBAC）を引き継げない。どちらも「消すと元に戻せない」ものとして同じブロックで守る。

代償は、環境を正規に片付けるときに `prevent_destroy` を外すコミットが 1 つ要ることである。global 層は環境の一生に 1 回しか消さないので許容する。消すことを明示的な操作にできる。

### Cloud SQL は PSC 単独にした

Cloud SQL の接続方式は、PSA（Private Service Access、VPC ピアリング）と PSC がある。PSA は VPC 全体のピアリング接続（共有リソース）に依存する。一方、データベースのパスワードを保管する Secret Manager の version には `create_before_destroy` が付いていて、これがインスタンスにも伝播する。PSA のときは、この伝播がネットワークモジュール全体に及んで `Error: Cycle` になった。

比べた案は以下のとおりである。

| 案 | 判断 |
|---|---|
| PSA のまま、依存先を接続リソース 1 点に絞る | 症状への対処であり、PSA が VPC 全体に依存する構造は残る。退けた |
| PSA と PSC を併用する | `Error: Cycle` の原因が残る。`private_network` は一度設定すると Terraform から外せないため、あとから PSA を外すには再作成が要る。退けた |
| **PSC 単独** | インスタンスの作成が network モジュールのどのリソースにも依存しなくなる。伝播の経路そのものがなくなる。採用した |

PSC 単独にすると、依存の向きが逆になる。network モジュールが database モジュールの output（`psc_service_attachment_link`）を受け取る側になり、database は network を一切参照しない。環境の root は、`psc_consumer_endpoints` のキーを output ではなく `var.database.instances` から作る。output をそのまま渡すと、まだ state に無いインスタンスの map がキーごと未確定になり、更地での `terraform import` が `for_each` で落ちるためである。

コンシューマ側は、Service Connection Policy（自動接続）ではなく、アドレスと forwarding rule を手で書いた。自動接続は便利だが、どのネットワークのリソースがどの Cloud SQL インスタンスに依存するかを、コードから追えなくなる。`target` に attachment を明示すれば、依存の向きをコード上で確かめられる。

受け入れた代償は 3 つある。

- Cloud SQL に関するリソースが 2 つのモジュールに分かれる。コンシューマ側は network、プロデューサ側は database が持つので、変更のときは両方を見る。
- `allow_psc_global_access` を指定していないため、エンドポイントには同じリージョンからしか届かない。ノードも Dataproc も同じリージョンにある。
- `recreate_closed_psc` を指定していないため、サービスアタッチメントが `CLOSED` になったときは forwarding rule を作り直す必要がある。

`psc_connection_status` を `postcondition` ではなく `check` で見るのは、forwarding rule の作成直後は `PENDING` のことがあり、`postcondition` だと同じ root の無関係な変更の plan と apply まで止まるためである。

## 関連するコードと手順

- [アーキテクチャ全体](../architecture.md)
- 環境の組み立て（infra root）: [../../../terraform/environments/gcp/test/infra/main.tf](../../../terraform/environments/gcp/test/infra/main.tf)、[README](../../../terraform/environments/gcp/test/infra/README.md)
- kubernetes 層: [../../../terraform/environments/gcp/test/kubernetes/README.md](../../../terraform/environments/gcp/test/kubernetes/README.md)
- global 層: [../../../terraform/global/gcp/main.tf](../../../terraform/global/gcp/main.tf)、[envs/test.tfvars](../../../terraform/global/gcp/envs/test.tfvars)
- Cloud SQL: [../../../terraform/modules/gcp/database/main.tf](../../../terraform/modules/gcp/database/main.tf)
- PSC のコンシューマ側: [../../../terraform/modules/gcp/network/main.tf](../../../terraform/modules/gcp/network/main.tf)
- GKE: [../../../terraform/modules/gcp/kubernetes-cluster/main.tf](../../../terraform/modules/gcp/kubernetes-cluster/main.tf)
- state 名と CI の組み立て: [../../../.gitlab-ci.yml](../../../.gitlab-ci.yml)、[../../../scripts/setup-gcp-test/lib/config.sh](../../../scripts/setup-gcp-test/lib/config.sh)
- global 層の apply と検査: [../../../scripts/setup-gcp-test/bootstrap-global.sh](../../../scripts/setup-gcp-test/bootstrap-global.sh)、[../../../scripts/setup-gcp-test/lib/common.sh](../../../scripts/setup-gcp-test/lib/common.sh)
- 手順書: [GKE への接続と、踏み台から Cloud SQL への接続](../setup/test/kubectl-access.md)、[手順書の一覧](../setup/README.md)
