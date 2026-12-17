# 使っているソフトウェアとライセンス

このリポジトリの構成が使う、他のプロジェクトのソフトウェア・イメージ・外部サービスの一覧です。GCP の test 環境（`terraform/environments/gcp/test`）が実際に使うものだけを載せています。

- バージョンは、`terraform.tfvars`、各モジュール、`.terraform.lock.hcl`、`.gitlab-ci.yml`、スクリプトの指定と一致させています。版を変えたら、この表も合わせて直してください。
- ライセンスは、各プロジェクトの公式リポジトリの表示（2026-11 時点）と、Scalar の製品案内にもとづきます。**使う前に、必ず公式の最新の条件を確認してください。**
- このリポジトリ自体のライセンスは [`LICENSE.txt`](LICENSE.txt)（Apache License 2.0）です。決め方は末尾の「[このリポジトリのライセンスの決め方](#このリポジトリのライセンスの決め方)」に書いています。

## Kubernetes 上のコンポーネント（Helm chart）

| コンポーネント | Helm chart | バージョン | ライセンス | 提供元 |
|---|---|---|---|---|
| Kong Gateway Operator | `kong-operator` | 1.3.0 | chart・Operator は Apache-2.0 | https://charts.konghq.com |
| Gateway API CRDs | kubernetes-sigs/gateway-api | 1.6.0 | Apache-2.0 | https://github.com/kubernetes-sigs/gateway-api |
| Keycloak | `keycloakx` | 7.1.9 | Keycloak・chart とも Apache-2.0 | https://codecentric.github.io/helm-charts |
| ScalarDB Cluster | `scalardb-cluster` | 1.10.4 | chart は Apache-2.0。**ScalarDB Cluster は Enterprise**（商用） | https://scalar-labs.github.io/helm-charts |
| ScalarDB Analytics Server | `scalardb-analytics-server` | 1.3.0 | chart は Apache-2.0。**ScalarDB Analytics は Enterprise Premium**（商用） | https://scalar-labs.github.io/helm-charts |
| Vault | `vault` | 0.32.0 | chart は MPL-2.0。**Vault サーバーは BSL 1.1**（OSS ではない。下記） | https://helm.releases.hashicorp.com |
| External Secrets Operator | `external-secrets` | 2.3.0 | Apache-2.0 | https://charts.external-secrets.io |
| Kyverno | `kyverno` | 3.9.1 | Apache-2.0 | https://kyverno.github.io/kyverno/ |
| Velero | `velero` | 12.0.2 | Apache-2.0 | https://vmware-tanzu.github.io/helm-charts |
| snapshot-controller（Velero のスナップショット用） | `snapshot-controller` | 4.0.0 | Apache-2.0 | https://piraeus.io/helm-charts/ |
| Kubecost | `kubecost` | 3.2.4 | chart は Apache-2.0。**製品・イメージの利用条件は IBM の条件を確認** | https://kubecost.github.io/kubecost |
| Grafana Alloy | `alloy` | 1.8.1 | Apache-2.0 | https://grafana.github.io/helm-charts |
| node-exporter | `prometheus-node-exporter` | 4.55.0 | Apache-2.0 | https://prometheus-community.github.io/helm-charts |
| kube-state-metrics | `kube-state-metrics` | 7.3.0 | Apache-2.0 | https://prometheus-community.github.io/helm-charts |
| VerticalPodAutoscaler オブジェクト | ローカル chart（`terraform/charts/vpa`） | — | このリポジトリのライセンス | このリポジトリ |

VPA 本体は GKE の組み込み機能を使います。

## このリポジトリに含めている他のプロジェクトのファイル

参照するだけでなく、ファイルそのものをこのリポジトリに置いているのは次だけです。

| 何を | 置き場所 | 取得元 | 改変 | ライセンス |
|---|---|---|---|---|
| Kyverno 公式ポリシー（Pod Security Standards Baseline の ValidatingPolicy 10 本） | `terraform/policies/pod-security-baseline/` | [`kyverno/policies` の `pod-security-vpol/baseline`](https://github.com/kyverno/policies/tree/ec478cb5996376c0d2f09520675805a8e33297c9/pod-security-vpol/baseline)（commit `ec478cb`） | なし（取得時の sha256 を `SHA256SUMS` に残し、`scripts/check-kyverno-policy-upstream.sh` で照合） | Apache-2.0 |

## コンテナイメージ

クラスター上で動くイメージです。Kyverno のポリシーで、この一覧（`terraform/environments/gcp/test/kubernetes/terraform.tfvars` の `allowed_images`）以外のイメージは動かせないようにしています。

| イメージ | バージョン | ライセンス | 使っているところ |
|---|---|---|---|
| `quay.io/keycloak/keycloak` | 26.5.5 | Apache-2.0 | Keycloak |
| `adorsys/keycloak-config-cli` | 6.5.1-26.5.5（digest 固定） | Apache-2.0 | Keycloak の realm 設定の投入 |
| `ghcr.io/external-secrets/external-secrets` | v2.3.0 | Apache-2.0 | External Secrets Operator |
| `kong/kong-gateway` | 3.14 | **Enterprise 版**（商用）。OSS 版もあり、使う版を選べる | Kong の DataPlane |
| `kong/kong-operator` | 2.2.0 | Apache-2.0 | Kong Gateway Operator |
| `grafana/alloy` | v1.16.1 | Apache-2.0 | メトリクス・ログの収集 |
| `registry.k8s.io/kube-state-metrics/kube-state-metrics` | v2.18.0 | Apache-2.0 | メトリクス |
| `quay.io/prometheus/node-exporter` | v1.11.1 | Apache-2.0 | メトリクス |
| `quay.io/prometheus-operator/prometheus-config-reloader` | v0.81.0 | Apache-2.0 | Alloy の設定の再読み込み |
| `hashicorp/vault` | 1.21.2 | **BSL 1.1** | Vault サーバー |
| `ghcr.io/scalar-labs/scalardb-cluster-node-byol-premium` | 3.17.3 | **商用**（ScalarDB Cluster Enterprise Premium） | ScalarDB Cluster |
| `ghcr.io/scalar-labs/scalardb-schema-loader` | 3.17.3 | Apache-2.0（ScalarDB） | スキーマの作成（`kubernetes/test/scalardb/schema-loader-job.yaml`） |
| `ghcr.io/scalar-labs/scalardb-analytics-server-byol` | 3.19.0 | **商用**（ScalarDB Analytics） | ScalarDB Analytics Server |
| `ghcr.io/scalar-labs/scalardb-analytics-cli` | 3.19.0（digest 固定） | **商用**（ScalarDB Analytics） | データソースの登録（`scripts/setup-gcp-test/register-analytics-datasource.sh`） |
| `busybox` | 1.36.1 | **GPL-2.0** | Schema Loader の Job の init container（DB の待ち合わせ） |
| `velero/velero` | v1.18.1 | Apache-2.0 | Velero |
| `velero/velero-plugin-for-gcp` | v1.14.1 | Apache-2.0 | Velero の GCS・スナップショット連携 |
| `registry.k8s.io/sig-storage/snapshot-controller` | v8.2.0 | Apache-2.0 | ボリュームスナップショット |
| `icr.io/ibm-finops/agent` | v1.0.25 | **IBM の条件を確認** | Kubecost |
| `icr.io/kubecost/cost-model` | 3.2.4 | **IBM の条件を確認** | Kubecost |
| `icr.io/kubecost/frontend` | 3.2.4 | **IBM の条件を確認** | Kubecost |
| `alpine/curl` | 8.17.0 | curl は curl ライセンス（MIT 系）。ベースの Alpine はパッケージごとに異なる | Kubecost chart の helm test |
| `reg.kyverno.io/kyverno/*`（kyverno・kyvernopre・background-controller・cleanup-controller・reports-controller・kyverno-cli） | v1.19.1 | Apache-2.0 | Kyverno |
| `ghcr.io/kyverno/readiness-checker` | v1.19.1 | Apache-2.0 | Kyverno の helm フック |

## Terraform と provider

| 項目 | バージョン | ライセンス |
|---|---|---|
| Terraform | 1.14.8 | **BSL 1.1**（OSS ではない。下記） |
| `hashicorp/google` | 7.46.2 | MPL-2.0 |
| `hashicorp/helm` | 2.17.0 | MPL-2.0 |
| `hashicorp/kubernetes` | 2.36.0 | MPL-2.0 |
| `hashicorp/vault` | 4.8.0 | MPL-2.0 |
| `hashicorp/random` | 3.7.2 | MPL-2.0 |
| `hashicorp/time` | 0.14.1 | MPL-2.0 |
| `hashicorp/null` | 3.3.0 | MPL-2.0 |
| `hashicorp/external` | 2.3.4 | MPL-2.0 |
| `hashicorp/http` | 3.6.0 | MPL-2.0 |
| `gavinbunney/kubectl` | 1.14.0 | MPL-2.0 |

provider の版は、各 root の `.terraform.lock.hcl` の値です。

## VM・マネージドサービスの上で動くもの

| 項目 | バージョン | ライセンス | 使っているところ |
|---|---|---|---|
| GitLab Runner | 19.4.1 | MIT | CI の self-hosted ランナー（Compute Engine の VM に入れる。`terraform/modules/gcp/gitlab-runner`） |
| Dataproc のイメージ | 2.2-debian12 | Google Cloud の利用規約（中の Spark などは Apache-2.0） | ScalarDB Analytics の Spark 実行環境 |
| ScalarDB Analytics の Spark コネクタ | 3.19.0 | **商用**（ScalarDB Analytics） | Dataproc から読み込む |

## 開発・CI のツール

このリポジトリには含めません。CI のジョブ（`.gitlab-ci.yml`）や手元の確認で使います。

| ツール | バージョン | ライセンス | 使っているところ |
|---|---|---|---|
| `hashicorp/terraform` イメージ（digest で固定） | 1.14.8 | BSL 1.1 | `terraform fmt` / `validate` / `plan` / `apply` |
| `google/cloud-sdk` イメージ | 584.0.0（digest 固定） | Apache-2.0 | GCP を操作するジョブ |
| ShellCheck（`koalaman/shellcheck-alpine`） | 0.11.0 | **GPL-3.0** | `shellcheck` ジョブ |
| `alpine` イメージ | 3.23.3 | パッケージごとに異なる | 検査スクリプト・通知のジョブ |
| kyverno CLI | v1.19.1 | Apache-2.0 | `terraform/policies` のテスト |
| tflint（`ghcr.io/terraform-linters/tflint`） | v0.55.0 | MPL-2.0 | `tflint` ジョブ |
| tflint-ruleset-google | 0.39.0 | MPL-2.0 | `tflint` ジョブ |
| Trivy（`aquasec/trivy`） | 0.63.0 | Apache-2.0 | `trivy` ジョブ |

## このリポジトリのライセンスの決め方

このリポジトリのライセンスは [`LICENSE.txt`](LICENSE.txt)（Apache License 2.0）です。上の表の各ライセンスを、公式リポジトリの表示（2026-11 時点）で確かめたうえで決めました。

- **他のプロジェクトのコードやバイナリは、Kyverno 公式ポリシー 10 本を除いて、このリポジトリに含めていません。** Helm chart は名前とバージョンで、イメージは名前とタグ（または digest）で、Gateway API の CRD は URL で参照するだけです。含まれるのは、Terraform・Helm values・Kustomize・スクリプトと、このリポジトリで書いたローカル chart（`terraform/charts/vpa`）と、上の「[このリポジトリに含めている他のプロジェクトのファイル](#このリポジトリに含めている他のプロジェクトのファイル)」に挙げた Kyverno 公式ポリシーです。参照するだけのものは、そのライセンスがこのリポジトリの配布条件を決めることはありません。
- **含めている Kyverno 公式ポリシーは Apache-2.0 で、このリポジトリと同じライセンスです。** 改変しておらず、取得元のファイルには著作権表示も NOTICE ファイルも無いため、Apache-2.0 の全文（`LICENSE.txt`）と取得元の明記で条件を満たします。
- **コピーレフト（GPL）のものは、参照だけで、含めていません。** busybox（GPL-2.0）はイメージ名で参照するだけで、ShellCheck（GPL-3.0）は開発時の道具です。Grafana・Loki・Tempo（AGPL v3）は使っていません。
- **BSL 1.1（Terraform・Vault）と商用（ScalarDB・Kong Enterprise・Kubecost）は、使う側の条件です。** このリポジトリの配布条件ではないので、利用者が各製品の条件を確認します。下の「ライセンスの注意」と README の「注意事項」に書いています。
- 参照先のうち、chart・provider・Operator の大半は Apache-2.0 か MPL-2.0 で、Apache-2.0 と矛盾しません。

## ライセンスの注意

- **Vault（サーバー 1.15 以降）と Terraform（1.6 以降）は BSL 1.1 です。** 自分の組織で使う分には、通常は問題になりませんが、競合する製品としてホストして提供する用途は制限されます。条件は HashiCorp（IBM）のライセンス文を読んでください。OSS のフォークが必要なら、Terraform には OpenTofu、Vault には OpenBao があります。このリポジトリは両者を試していません。
- **ScalarDB Cluster、ScalarDB Analytics、Kong Gateway（Enterprise）は商用のライセンスが要ります。** Helm chart が Apache-2.0 でも、イメージや製品の利用には別の条件が付きます。
- **Kubecost**（3.x、IBM）は、chart が Apache-2.0 でも、イメージと製品の利用条件は IBM の案内を確認してください。
- **busybox は GPL-2.0 です。** イメージをそのまま使う分には問題になりませんが、改変して再配布するときは GPL の条件に従います。
- **GitLab**（リポジトリ、CI/CD、Container Registry、Terraform state の保存先）は、使うプランの機能（Ultimate など）に依存する部分があります。
- **Grafana、Loki、Tempo は、このリポジトリには含めておらず、GCP の test 環境でも動かしていません。** メトリクス・ログ・トレースは Grafana Alloy（Apache-2.0）で集め、GitLab Observability に送っています。モジュールには、Grafana を使う構成向けの任意の設定（Keycloak の `kong-grafana` クライアント定義 `terraform/modules/kubernetes/keycloak-config-cli/realm-config/clients/kong-grafana.yaml.tpl` など）が残っていますが、test 環境では選んでおらず、Grafana はデプロイされません。Grafana・Loki・Tempo は AGPL v3 なので、追加するときは条件を確認してください。

## OSS ではないもの・外部サービス

- **Google Cloud**: GKE、Cloud SQL、Cloud KMS、Cloud DNS、Secret Manager、Cloud Storage、Dataproc（オプション）など。
- **GitLab**: リポジトリ、CI/CD、Container Registry、Terraform state の保存先。
- **GitLab Observability**: メトリクス・ログ・トレースの送信先。
- **Kong Konnect**: Kong の Control Plane（SaaS）。
