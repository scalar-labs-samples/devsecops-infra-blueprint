# アーキテクチャ（GCP 標準構成・test）

GCP 上に、ScalarDB を中心としたアプリケーション基盤を作る標準構成です。1 つの Google Cloud プロジェクトに環境を 1 つ作り、壊しても CI で作り直せることを前提にしています。

![GCP 標準構成（Test）](images/architecture-gcp-test.webp)

凡例: 実線の青は利用者のリクエスト、緑は管理・CI/CD・GitOps、橙は監視・ログ・バックアップ、赤は鍵・シークレット、紫は DB 接続です。点線の枠は、変数で有効にするオプションです。

## 構成の概要

| 層 | 内容 |
|---|---|
| ネットワーク | カスタムモードの VPC（リージョン `asia-northeast1`）。private subnet に GKE、別の data subnet に Cloud SQL 用の PSC エンドポイント。Cloud Router と Cloud NAT（静的 IP 1 つ）で外向き通信 |
| Kubernetes | GKE Standard（リージョナル、private nodes、Dataplane V2、Workload Identity）。`system`（On-Demand）と `app`（Spot）の 2 つのノードプール |
| データベース | Cloud SQL for PostgreSQL（PSC で接続）。ScalarDB 用と ScalarDB Analytics カタログ用の 2 つ |
| 公開 | Kong が作る外部パススルー NLB（HTTP 80）。ホスト名は Cloud DNS のゾーンで解決 |
| 運用アクセス | 踏み台 VM（IAP 経由）。GitLab Runner VM（CI からの apply 用） |
| シークレット | Vault（standalone 1 台、Cloud KMS で auto-unseal）。External Secrets Operator が Kubernetes の Secret に同期 |

## Namespace ごとの役割

| Namespace | 内容 |
|---|---|
| `kong` | Kong Gateway Operator と DataPlane。Control Plane は Konnect |
| `auth` | Keycloak（OIDC） |
| `scalardb` | ScalarDB Cluster（JDBC で Cloud SQL に接続） |
| `scalardb-analytics` | ScalarDB Analytics Server（オプション。メータリング先は GCS） |
| `external-secrets` | External Secrets Operator と ClusterSecretStore（Vault 参照） |
| `vault` | Vault 1 台。到達は port-forward |
| `kyverno` | Kyverno（Pod Security は Deny、アプリ系は Audit） |
| `kubecost` | コスト可視化。UI は Kong と Keycloak で管理者だけに公開 |
| `monitoring` | Alloy、node-exporter、kube-state-metrics。送信先は GitLab Observability |
| `velero` | バックアップ（GCS、保持 7 日） |
| アプリ用 namespace | kubectl / helm でデプロイ（GitOps なし） |

VerticalPodAutoscaler（GKE 組み込み）のオブジェクトは、各 namespace に Terraform が作ります。

## 運用上の前提

- CIDR、リージョン、マシンタイプは `terraform.tfvars` の既定値です。
- Runner VM と踏み台 VM は、スケジュールで夜間停止します。GKE と Cloud SQL は、CI のジョブで停止・起動します（`scripts/env-gcp.sh`）。
- WAF と監査ログの Sink は、既定の構成には含まれていません。

## 外部（利用者が用意するもの）

- GitLab（リポジトリ、CI/CD、Container Registry、Terraform state）
- GitLab Observability（OTLP でメトリクス・ログ・トレースを受ける）
- Kong Konnect（Control Plane の SaaS）
- 親 DNS ゾーン（利用者のドメイン。NS 委任は手作業）

## 関連

- 使っている OSS とバージョン: [THIRD-PARTY-LICENSES.md](../../THIRD-PARTY-LICENSES.md)
