# 設計（GCP）

GCP の構成が「いまどうなっていて、なぜそうしたか」を、テーマごとに説明した読み物です。設定値はこのリポジトリ固有ですが、判断の理由は、他の環境やクラウドでも使える考え方です。

- 各文書は「いまの構成」「なぜそうしたか」「関連するコードと手順」の順に書いてあります。内容は、このリポジトリのコードに合わせています。
- 構成の全体像は [アーキテクチャ](../architecture.md) を、動かす手順は [手順書](../setup/README.md) を読んでください。
- このリポジトリに含めていない構成（AWS など）とは比べず、GCP の構成だけで読めるように書いています。

| 文書 | 内容 |
|---|---|
| [基盤の設計（GCP）](platform.md) | GKE、Cloud SQL の PSC 接続、Terraform の state の分け方、`prevent_destroy` |
| [CI/CD の設計（GCP）](ci.md) | plan と apply の権限の分け方、環境ごとの CI 変数、Runner の作り方 |
| [シークレットの設計（GCP）](secrets.md) | Vault、External Secrets Operator、Terraform の Vault 認証、パスワードを state に残さない方法 |
| [API ゲートウェイと外部ロードバランサーの設計（GCP）](gateway.md) | Kong と Konnect、外部ロードバランサー |
| [ポリシーとスケーリングの設計（GCP）](policy-and-scaling.md) | Kyverno による Pod Security、VPA |
| [ScalarDB Analytics の設計（GCP）](analytics.md) | ScalarDB Analytics の使用量記録（Workload Identity） |
