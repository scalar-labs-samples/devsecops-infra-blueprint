# ポリシーとスケーリングの設計（GCP）

Kubernetes 上のポリシー（Kyverno による Pod Security）と、リソース要求のスケーリング（VerticalPodAutoscaler、以下 VPA）の構成と、その理由を説明する。

## いまの構成

### Pod Security は Kyverno が全 namespace を守る

- Pod Security Standards の baseline は、Kyverno 公式の `pod-security-vpol/baseline`（`ValidatingPolicy` 10 本）で検査する。`terraform/policies/pod-security-baseline/` に無改変で置き、取得時の sha256 を `SHA256SUMS` に残している。CI の `kyverno_policy_test` が `scripts/check-kyverno-policy-upstream.sh` で照合するので、ファイルを書き換えると落ちる。
- 環境で変わる値は、`modules/kubernetes/kyverno` が適用時に上書きする。
  - `validationActions`: tfvars の `policy_failure_actions` で `Enforce`（Deny）か `Audit` を選ぶ。
  - `failurePolicy`: `Fail` を明示する。Kyverno が応答しないとき、Pod の作成は拒否される側に倒れる。
  - `autogen`: `spec.autogen.podControllers` に 6 種（cronjobs / daemonsets / deployments / jobs / replicasets / statefulsets）を明示する。Deployment などを apply した時点で拒否できる。
- GCP の test では、10 本すべてを `Enforce` にしている。module の既定は、`disallow-host-namespaces` と `disallow-privileged-containers` が `Enforce`、残りの 8 本は `Audit` である。
- `kubectl debug` の ephemeral container は `pods/ephemeralcontainers` への UPDATE で入るため、公式ポリシーの対象（`pods`）では届かない。module は同じ式で `pods/ephemeralcontainers` だけを見る `<名前>-ephemeral` を 10 本作り、Deny / Audit は元のポリシーの値を継ぐ。この検査に必要な読み取り権限の ClusterRole は、ポリシーより先に apply する。
- 除外は、namespace の一覧ではなく `PolicyException` で書く。`privileged_namespaces` と `system_namespaces` は空のままで、例外は `terraform/policies/exceptions/` のファイルを環境ごとに選んで入れる。GCP の test では以下の 4 つを入れている。
  - `gke-managed-namespaces`（GKE が入れる namespace）
  - `kong-ingress-service`（Kong の LoadBalancer Service）
  - `node-exporter`（hostNetwork・hostPath などを使う chart）
  - `scalardb-analytics-internal-lb`（Dataproc から繋ぐ内部 LoadBalancer）
- `PolicyException` は kyverno namespace に置くものだけが効くよう、chart で絞っている。アプリの namespace に例外を置いてポリシーを外すことはできない。
- `gke-managed-namespaces` には、免除した範囲を Audit だけで当てる写し（`<名前>-exempt-audit`）も作っている。免除された Pod が、例外を外したら何で fail になるかを PolicyReport で見るためである。
- Pod Security 以外にも、`require-labels`、`restrict-service-type`、`restrict-image-allowlist`、HTTPRoute 向けの検査、ノードプール向けの検査を同じ仕組みで入れている。イメージの署名検証（`verify-image-signature`）は `ClusterPolicy` で、既定は Audit である。
- このリポジトリは、Pod Security Admission（PSA）の namespace ラベルを管理していない。

### VPA は requests だけを動かす

- VPA 本体と CRD は GKE 組み込みで、infra 層の `enable_vertical_pod_autoscaling = true` で有効になる。kubernetes 層の `modules/kubernetes/vpa` は、VPA オブジェクトだけをローカル chart（`terraform/charts/vpa`）で各 namespace に作る。CRD がまだ無いのに有効化すると、plan の `precondition` が止める。
- chart の既定は `controlledValues: RequestsOnly` である。VPA が動かすのは requests だけで、limits は各 chart の値のまま残る。`minAllowed` / `maxAllowed` の既定も chart に置き、対象ごとに上書きできる。
- 既定の `updateMode` は `Off`（推奨値を出すだけ）である。GCP 用の `values-gcp.yaml` が `InPlaceOrRecreate` に上げ、Pod を再起動せずに requests を書き換える。できなければ作り直す。
- 対象は、ワークロードの性質で A〜F に分類し、VPA に `example.io/vpa-class` ラベルで付ける。
  - A: 状態を持たないコントローラ
  - B: admission webhook のサーバ
  - C: たまにしか動かないもの
  - D: DaemonSet
  - E: 状態を持つもの
  - F: JVM
- JVM（Keycloak、ScalarDB）は `controlledResources: [cpu]` で、CPU だけを動かす。ヒープは memory の limits の割合で決まり、memory の推奨値は当てにならないためである。
- admission webhook のサーバは、作り直しに落ちると webhook が止まる。Kyverno の admission controller は CPU の下限（`minAllowed`）を置いている。
- kube-system とクラウドが持つ namespace は、対象にしていない。

## なぜそうしたか

### Pod Security は Kyverno を主にした

比べたのは、PSA に寄せる案、少数の自作ポリシーを使い続ける案、公式ポリシーに置き換える案である。

| 案 | 判断 |
|---|---|
| PSA（namespace ラベル `enforce=baseline`）に寄せ、Kyverno の Pod Security を持たない | 守りが減る。ラベルの無い namespace は制限なし（`privileged`）として扱われ、貼り忘れに気づく仕組みも無い。さらに PSA の enforce は Pod にだけ効くので、Deployment の apply は通り、`rollout status` の時間切れとして違反が現れる。退けた |
| 少数の自作ポリシーで baseline を再現する | `initContainers` / `ephemeralContainers` の特権、hostPath、capabilities などの取りこぼしを自分で保守することになる。退けた |
| **Kyverno 公式の baseline に置き換える** | baseline の全項目を、全 namespace で、Deployment の apply 時点で拒否できる。ポリシーの中身を保守しなくてよい。採用した |

Kyverno の webhook は `Fail` で動くので、Kyverno が止まると Pod の作成は拒否される。「Kyverno が落ちたら PSA が守る」という前提は成り立たないため、PSA を保険として頼る案も取らなかった。

### 公式ファイルは無改変で置く

公式ポリシーを書き換えると、上流の更新に追随できなくなる。そこで、ファイルは `SHA256SUMS` と照合して無改変に保ち、変えたい値は module が適用時に上書きする。

上書きの理由は 3 つある。

- **`autogen` の明示**: Kyverno のドキュメントは、`spec.autogen` を省いたときに Deployment などへ展開されるかを書いていない。既定に頼らず明示し、module の `precondition`（`autogen_ineligible_policies`）が、Kyverno が展開できない形になっていないかを plan で確かめる。
- **`failurePolicy` の明示**: 公式ポリシーは指定していない。Kyverno 停止時に素通りさせない意図をコードに残す。
- **ephemeral container は別のポリシーにする**: 元のポリシーに `pods/ephemeralcontainers` の rule を足すと、Kyverno の autogen が働かなくなり、Deployment の apply 時点で拒否できなくなる。そのため元のファイルには触らず、別名のポリシーを module が作る。

### 除外は `PolicyException` に集める

namespace の一覧で除外すると、その namespace のあらゆる Pod が検査を外れる。`PolicyException` なら、namespace に加えてラベルやイメージ、ポート、hostPath を `matchConditions` で絞れる。たとえば `node-exporter` の例外は、chart が使う範囲の外へ出たものを免除しない。

例外は、その環境で動いているものだけを選んで入れる。無いツールの例外を入れると、同じ名前の namespace を作るだけで検査を外せてしまうためである。tfvars から外した例外は、apply が `kubectl apply`（prune しない）のあとで消す。

例外は元のポリシーの名前だけを指し、`-ephemeral` には効かない。例外で通っている Pod には、`kubectl debug` で ephemeral container を足せない。これは意図した挙動で、そうした Pod はノード側から調べる。

### Audit で入れてから Enforce に上げる

`disallow-host-namespaces` と `disallow-privileged-containers` 以外は、module の既定が `Audit` である。新しい環境では、PolicyReport の `fail` が 0 になってから、tfvars で `Enforce` に上げる。capabilities や hostPath のように、インフラコンポーネントが使う項目も検査するので、止める前に引っかかるものがある。まず `Audit` で洗い出し、例外を決めてから止める。

### VPA は `RequestsOnly` にした

VPA の `controlledValues` の既定は `RequestsAndLimits` で、requests と limits の比を保ったまま limits も動かす。GCP の test では、requests に対して limits が 3〜5 倍あるものが多く、推奨値は CPU で今の 1/5〜1/10 になるものが多い。

| 案 | 判断 |
|---|---|
| `RequestsAndLimits`（既定） | limits も同じ比率で下がり、起動時のスパイクで OOMKilled になる上限が下がる。Kubernetes 1.35 では memory limit の縮小が Pod を作り直さずに通りうるので、上限が下がったことに気づけない。1.34 以前では作り直しが増える。退けた |
| **`RequestsOnly`** | limits は chart の値のままで、OOMKilled になる条件は変わらない。memory limit を縮めるための作り直しも起きない。採用した |

最適化の目的は、スケジューリングで予約する量（requests）を実態に合わせることで、上限（limits）を下げることではない。`RequestsOnly` なら、limits 起因の障害の条件を保ったまま、その目的を達成できる。JVM のヒープも、memory limit に対する割合で決まるので影響を受けない。

受け入れた代償は、requests と limits の差が広がることである。ノードの limits の合計は変わらないまま requests が減るので、overcommit が増える。同じノードに Pod が多く載り、ノード全体の memory が足りなくなると、kubelet の eviction が起きやすくなる。limits が過大で eviction が観測されたら、limits を見直す。これは VPA とは別の作業で、limits は引き続き人が決める値である。

### `Off` から始めて、対象ごとに上げる

新しく入れる環境では、まず推奨値を出すだけの `Off` で始める。`InPlaceOrRecreate` に上げるのは `values-<クラウド>.yaml` で行い、共通の chart は `Off` のまま残す。admission webhook のサーバは、作り直しに落ちると webhook が止まる（Kyverno で約 30 秒の停止を実測した）。1 replica のまま `InPlaceOrRecreate` にしているのは test だけで、複数 replica と PodDisruptionBudget を置いた環境で使うことが前提である。

## 関連するコードと手順

- [アーキテクチャ全体](../architecture.md)
- Kyverno の module: [../../../terraform/modules/kubernetes/kyverno/main.tf](../../../terraform/modules/kubernetes/kyverno/main.tf)、[variables.tf](../../../terraform/modules/kubernetes/kyverno/variables.tf)
- ポリシーの定義と説明: [../../../terraform/policies/README.md](../../../terraform/policies/README.md)
- 公式ポリシー（無改変）: [../../../terraform/policies/pod-security-baseline/](../../../terraform/policies/pod-security-baseline/)、[SHA256SUMS](../../../terraform/policies/pod-security-baseline/SHA256SUMS)
- 例外: [../../../terraform/policies/exceptions/](../../../terraform/policies/exceptions/)
- ポリシーのテスト: [../../../terraform/policies/tests/](../../../terraform/policies/tests/)、[../../../scripts/check-kyverno-policy-upstream.sh](../../../scripts/check-kyverno-policy-upstream.sh)
- GCP test の Kyverno の設定: [../../../terraform/environments/gcp/test/kubernetes/terraform.tfvars](../../../terraform/environments/gcp/test/kubernetes/terraform.tfvars)
- VPA の module と chart: [../../../terraform/modules/kubernetes/vpa/main.tf](../../../terraform/modules/kubernetes/vpa/main.tf)、[../../../terraform/charts/vpa/values.yaml](../../../terraform/charts/vpa/values.yaml)、[values-gcp.yaml](../../../terraform/charts/vpa/values-gcp.yaml)
- GKE の VPA の有効化: [../../../terraform/modules/gcp/kubernetes-cluster/main.tf](../../../terraform/modules/gcp/kubernetes-cluster/main.tf)
- 夜間停止での Kyverno の扱い: [../../../scripts/env-gcp/stop-workloads.sh](../../../scripts/env-gcp/stop-workloads.sh)
