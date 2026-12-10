# ScalarDB Analytics の設計（GCP）

ScalarDB Analytics Server が使用量の記録（メータリング）を GCS に書くときの認証と権限の設計を説明する。静的なキーを発行せず、Workload Identity で書く方式を中心に、サーバーの Secret とネットワークの扱いにも触れる。

## いまの構成

### メータリングは Workload Identity で GCS に書く

Analytics Server は、メータリングのレコードを専用の GCS バケット（`my-infra-<環境>-analytics-metering`）に書く。認証にアクセスキーや SA の JSON 鍵は使わない。Pod が Workload Identity から取るトークン（Application Default Credentials）で書く。

```
Pod（KSA: scalardb-analytics/scalardb-analytics-server）
  └─ Workload Identity ─→ GSA（メータリング用）
                            └─ メータリングバケットにだけ書き込み権限
```

| 要素 | 内容 |
|---|---|
| GSA | `workload_identities` に `scalardb_analytics` として 1 つ足す。プロジェクトのロールは持たない（`roles = []`） |
| KSA | `modules/kubernetes/scalardb-analytics` が `scalardb-analytics-server` を作り、GSA を指す `iam.gke.io/gcp-service-account` アノテーションを付ける。KSA から GSA への `roles/iam.workloadIdentityUser` は `modules/gcp/kubernetes-cluster` が付ける |
| バケットの権限 | `modules/gcp/storage` が、バケット単位で `roles/storage.objectCreator` と `roles/storage.objectViewer` を付ける |
| `current` の上書き | 月が替わった最初の書き込みで、バケット直下の `current` を上書きする。GCS の上書きには `storage.objects.delete` が要るため、`roles/storage.objectUser` を `current` だけに IAM Condition で付ける |
| サーバーの設定 | `charts/scalardb-analytics/values-test-gcp.yaml` に `metering.storage.provider=google-cloud-storage` と `containerName=<バケット名>` を書く。`accessKeyId` と `secretAccessKey` は書かない |

バケットは均一なバケットレベルアクセス、公開アクセス防止の強制、ソフト削除なしで作る。ほぼ追記で、短期保持（既定 90 日で削除、30 日で NEARLINE）の用途だからである。さらにバケットには、既定で付く `roles/storage.legacyObjectReader` の付与を空にする binding を置き、`roles/viewer` を持つ plan 用 SA から中身を読めなくしている。

### Secret にメータリングのキーを載せない

サーバーの Secret（`scalardb-analytics-server-secret`）は ExternalSecret が Vault から作る。モジュールの `secret_keys` で載せるキーの集合を選べる。GCP の呼び出しは `["license", "catalog_db"]` で、`metering` を外している。メータリングのキーは Vault にも Secret にも存在しない。`metering` を外したまま `metering_remote_secret_key` を渡すと、モジュールの検証が止める。

### メタデータサーバーへの egress

Analytics の namespace の NetworkPolicy は、egress を DNS、データサブネットの 5432、443 に絞っている。GKE の Dataplane V2 では、Workload Identity のトークンを取るためのメタデータサーバー（`169.254.169.254/32` の 80 番）への許可が別に要る。`metadata_server_egress` でこの規則を足している。塞いだままだと、権限が正しくても認証が失敗する。

### 整合を plan で止める

以下の組み合わせは、実行時ではなく plan で止める。

- `scalardb_analytics_enabled = true` なのに、`workload_identities.scalardb_analytics` が `namespace = "scalardb-analytics"`、`service_account = "scalardb-analytics-server"` になっていない（`infra/scalardb-analytics.tf` の precondition）。GSA が無い、または別の KSA に紐付いたままだと、Pod は起動してメータリングの書き込みだけが失敗する。
- `values-test-gcp.yaml` に `metering.storage.prefix` を設定した（kubernetes 層の整合ガード）。`current` が `<prefix>/current` に移り、IAM Condition が指すバケット直下の `current` と合わなくなる。

## なぜそうしたか

### 静的キーを作らない

メータリングの書き込みを、発行したキー（SA キーや HMAC キー）で認証する方式も取れる。しかしその形にすると、3 つの問題が出る。

- 組織ポリシー `constraints/iam.disableServiceAccountKeyCreation` で、SA キーの発行が禁止されていることがある。
- `google_service_account_key` や `google_storage_hmac_key` を Terraform で作ると、秘密の値が state に平文で入る。
- 環境を作り直すとき、state を捨てるとキーを持つ主体が孤児として残りうる。

Workload Identity なら、キーが存在しない。state にも Vault にも秘密が無く、環境を作り直しても孤児が残らず、権限はバケット単位の IAM で絞れる。長期の静的な認証情報を避けてワークロード ID を使う、という基盤全体の方針にも合う。

| 案 | 判断 |
|---|---|
| Workload Identity（ADC） | 採用 |
| HMAC キー（S3 互換）を Terraform の外で発行して Vault に入れる | 退けた。長期の静的キーが残り、発行、ローテーション、削除が手作業になる |
| SA キー（JSON）を発行する | 退けた。サーバーにキーファイルを渡す設定項目が無く、禁止されていることもあり、state に入る問題は HMAC と同じ |

この方式を使うには、ADC に対応した版の ScalarDB Analytics が要る。

### 権限は書き込みに必要な最小にした

メータリング本体のレコードは毎回新しい名前で書き、当月ディレクトリの `<月>/_PREVIOUS` も月替わりの最初の書き込みで新規に作るだけなので、`delete` は要らない。上書きするのは `current` だけである。そこで、通常の権限は `objectCreator` と `objectViewer` に留め、`delete` を含む `objectUser` は `current` 1 つにしか付けない。書き手の削除権限を広げるときは、バケットがバージョニングもソフト削除も持たない前提を見直す必要がある。

GSA にプロジェクト全体のロールは付けない。`roles/storage.objectUser` は `storage.buckets.get` を含まないので、サーバーがそれを要求して 403 になった場合は、ロールを広げて対応する。

### メタデータサーバーへの通信を明示的に許す

NetworkPolicy で出口を絞った namespace では、Workload Identity のトークン取得先への通信も、他の宛先と同じく許可がいる。認証の設定が正しくても、通信が塞がれていれば失敗する。失敗の見た目が「認証情報が無い」に近く、原因の切り分けが難しいので、許可を設定として明示している。

## 関連するコードと手順

- バケットと IAM: [`terraform/modules/gcp/storage/main.tf`](../../../terraform/modules/gcp/storage/main.tf)
- GSA と KSA の紐付け: [`terraform/modules/gcp/kubernetes-cluster/main.tf`](../../../terraform/modules/gcp/kubernetes-cluster/main.tf)、[`terraform/environments/gcp/test/infra/terraform.tfvars`](../../../terraform/environments/gcp/test/infra/terraform.tfvars)（`workload_identities`）
- infra 層の整合検査: [`terraform/environments/gcp/test/infra/scalardb-analytics.tf`](../../../terraform/environments/gcp/test/infra/scalardb-analytics.tf)
- Analytics Server のモジュール: [`terraform/modules/kubernetes/scalardb-analytics/main.tf`](../../../terraform/modules/kubernetes/scalardb-analytics/main.tf)
- 呼び出し側（`secret_keys`、`metadata_server_egress`）: [`terraform/environments/gcp/test/kubernetes/main.tf`](../../../terraform/environments/gcp/test/kubernetes/main.tf)
- サーバーの設定: [`terraform/charts/scalardb-analytics/values-test-gcp.yaml`](../../../terraform/charts/scalardb-analytics/values-test-gcp.yaml)
- Vault への登録（カタログ DB とライセンス）: [`scripts/setup-gcp-test/put-vault-secrets.sh`](../../../scripts/setup-gcp-test/put-vault-secrets.sh)
- DB ロールの作成: [`scripts/setup-gcp-test/create-db-roles.sh`](../../../scripts/setup-gcp-test/create-db-roles.sh)
- データソースの登録: [`scripts/setup-gcp-test/register-analytics-datasource.sh`](../../../scripts/setup-gcp-test/register-analytics-datasource.sh)
- シークレット全体の設計: [`secrets.md`](secrets.md)
- 構成全体: [`../architecture.md`](../architecture.md)
