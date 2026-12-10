# Scalar DevSecOps Infrastructure Blueprint for AI-Assisted Development

（リポジトリ名: `devsecops-infra-blueprint`）

Kubernetes 上に ScalarDB を中心としたアプリケーション基盤を作るための、インフラ構成のテンプレート（Terraform / Helm values / Kustomize / スクリプト）です。

> **参考実装です。** 無保証で、サポートやメンテナンスは保証しません。issue・プルリクエストは受け付けていません。本番投入を意図したものではありません。詳しくは「[注意事項](#注意事項)」を読んでください。

## まず読むもの

- **[docs/](docs/README.md)** — ドキュメントの索引（クラウド別）
- **[docs/gcp/architecture.md](docs/gcp/architecture.md)** — 構成図と、層・namespace ごとの役割
- **[THIRD-PARTY-LICENSES.md](THIRD-PARTY-LICENSES.md)** — 使っているソフトウェアとバージョン、ライセンス
- **[docs/gcp/setup/](docs/gcp/setup/README.md)** — 環境構築・運用の手順書（GKE への接続、Runner、Vault、ドメイン）
- **[docs/gcp/design/](docs/gcp/design/README.md)** — 設計（なぜそうしたか。CI、シークレット、Kong、基盤、ポリシー、ScalarDB Analytics）

## 対応しているクラウド

| クラウド | 状況 |
|---|---|
| Google Cloud (GCP) | 対応（このリポジトリの内容） |
| AWS | 今後追加する予定 |
| Azure | 今後追加する予定 |

今は GCP の構成だけを置いています。他のクラウドは、用意でき次第このリポジトリに追加します。ディレクトリ構成は、複数のクラウドを並べて置ける形にしてあります。

## リポジトリ構成

```
.
├── terraform/
│   ├── global/gcp/                  # プロジェクト単位の土台（CI が使う IAM・Workload Identity 連携）
│   ├── environments/gcp/test/       # 環境ごとの root module（infra / kubernetes の 2 層）
│   ├── modules/
│   │   ├── gcp/                     # GCP リソース
│   │   ├── kubernetes/              # クラウド非依存の K8s リソース（Helm release 等）
│   │   ├── vault/                   # Vault の中身（KV・policy・auth role）
│   │   └── contracts/               # infra 層 → kubernetes 層の受け渡し（platform output）の型検査
│   ├── charts/                      # 各コンポーネントの Helm values
│   └── policies/                    # Kyverno のポリシーと例外
├── kubernetes/                      # Terraform でも Helm values でもない K8s マニフェスト（Kong 等）
└── scripts/                         # セットアップ・停止/起動・静的検査・そのテスト
```

## 管理コンポーネント

| コンポーネント | 役割 |
|---|---|
| GKE | アプリ・ミドルウェアを動かす Kubernetes クラスター |
| VPC | クラスター・データベースが属するネットワーク基盤 |
| Cloud SQL | ScalarDB・Keycloak のバックエンド DB（PostgreSQL） |
| Dataproc | ScalarDB Analytics の Spark 実行環境 |
| Vault | シークレット管理（DB パスワード・ライセンスキー等） |
| External Secrets Operator | Vault から K8s Secret への同期 |
| Kong Gateway Operator | API ゲートウェイ（Data Plane はクラスター上、Control Plane は Konnect） |
| ScalarDB Cluster | トランザクション管理ミドルウェア |
| ScalarDB Analytics | ScalarDB データの分析サーバー |
| Keycloak | 認証・認可（OIDC） |
| Kyverno | ポリシーによる K8s リソースの検証 |
| GitLab Runner | CI/CD の self-hosted ランナー |

## 前提条件

使うには、次のものが必要です。

- Google Cloud のプロジェクト（環境ごとに 1 つ）と、そこで作業できる権限
- GitLab のプロジェクト（CI/CD、Container Registry、Terraform state の保存先）
- Kong Konnect のアカウント（Kong の Control Plane）
- 公開に使うドメイン（NS 委任は手作業）
- ローカルのツール: Terraform、`gcloud`、`kubectl`、ShellCheck（版は下の「ローカル開発ツール」を参照）

## 使い方の入口

環境構築のスクリプトは `scripts/setup-gcp-test.sh` です。まず、できることと手順を確認してください。

```bash
./scripts/setup-gcp-test.sh list              # ステップの一覧
./scripts/setup-gcp-test.sh preflight         # 事前確認
./scripts/setup-gcp-test.sh all --dry-run     # 実行せずに流れを確認
```

実行前に、`terraform/environments/gcp/test/*/terraform.tfvars` の値（ドメイン、プロジェクト ID など）を自分のものに置き換えてください。ここに入っている値はダミーです。詳しい手順は [docs/gcp/setup/](docs/gcp/setup/README.md) を参照してください。手順書のコマンドは、このリポジトリの内容で通しで実行して確かめてはいません（参照用）。

## 読みどころ（コード）

| 知りたいこと | ファイル |
|---|---|
| GKE・ネットワーク・Cloud SQL（PSC 接続）の組み立て | `terraform/environments/gcp/test/infra/main.tf`、`terraform/modules/gcp/` |
| Kubernetes 上のコンポーネントの組み立て（infra 層からの受け渡し含む） | `terraform/environments/gcp/test/kubernetes/main.tf`、`terraform/modules/kubernetes/` |
| 各コンポーネントの Helm values | `terraform/charts/` |
| API ゲートウェイ（Kong・Gateway API）の構成 | `terraform/modules/kubernetes/kong`、`kubernetes/test/kong/` |
| ScalarDB Cluster / Keycloak / Vault / External Secrets | `terraform/modules/kubernetes/{scalardb,keycloak,external-secrets}`、`terraform/modules/vault` |
| Kubernetes のポリシー（Kyverno） | `terraform/policies/` |
| 環境構築・停止/起動のスクリプト | `scripts/setup-gcp-test.sh`、`scripts/env-gcp.sh` |
| CI で何を検査しているか | `.gitlab-ci.yml`、`scripts/` の検査スクリプト |

## CI について

`.gitlab-ci.yml` は **GitLab CI でしか動きません。** GitHub Actions では動かないので、GitHub 上でそのまま CI を回すことはできません。CI で何を検査しているかの参考として置いています。

`scripts/` 配下の検査スクリプトには、`.gitlab-ci.yml` を読むものがあります。手元で実行するときは、リポジトリのルートで動かしてください。

## ローカル開発ツール

CI と手元で結果を一致させるため、以下は CI と同じ版を使います。版を上げるときは `.gitlab-ci.yml` とこの表を同時に更新します。

| ツール | 版 | CI での使用箇所 |
|---|---|---|
| ShellCheck | 0.11.0 | `shellcheck` ジョブ（`scripts/` 配下の `*.sh` 全件） |
| Terraform | 1.14.8（イメージは digest で固定） | `default.image`（`terraform fmt` / `validate` / `plan` / `apply`） |

`scripts/` 配下を編集したら、push 前にローカルで確認できます。

```bash
shellcheck -x $(find scripts -type f -name '*.sh' | sort)
```

## 注意事項

- **参考実装です。** 本番投入を意図していません。そのまま本番で使えることは保証しません。自分の環境に合わせて、内容を確認し、変更してから使ってください。
- **無保証です。** サポートやメンテナンスは保証しません。issue・プルリクエストは受け付けていません（[CONTRIBUTING.md](CONTRIBUTING.md)）。
- **設定ファイルの値はすべてダミーです。** ドメイン、プロジェクト ID、メールアドレスなどは、自分の値に置き換えてください。秘密情報（トークン・パスワード・鍵）は含まれていません。
- **GCP の構成だけを置いています。** AWS など他のクラウドは、今後追加する予定です。
- **ScalarDB など商用の製品を含みます。** ライセンスの条件は、各製品の公式の案内を確認してください。
- **このリポジトリのライセンスは Apache License 2.0 です。** 全文は [LICENSE.txt](LICENSE.txt) です。使っているソフトウェアごとのライセンスは、[THIRD-PARTY-LICENSES.md](THIRD-PARTY-LICENSES.md) にまとめています。このリポジトリは Terraform・Helm values・スクリプトだけを持ち、他のプロジェクトのコードやバイナリは含みません。
- **CI は GitLab 専用です。** 詳しくは「CI について」を読んでください。
