# policies

Kyverno のポリシー定義（YAML）。Terraform（`modules/kubernetes/kyverno`）が読んで適用し、CI の `kyverno_policy_test` が同じファイルを `kyverno test` で検査する。

ファイルに書くのはルールの中身だけ。環境ごとに変わる値（Audit / Deny、`failurePolicy`、autogen、除外 namespace）は module が適用時に上書きする。許可イメージや `base_domain` のようにルールの中で使う値は `spec.variables` にテスト用の値で書き、module が同じ名前の変数の式を置き換える（`validating_policy_variable_overrides`）。

| ディレクトリ | 中身 |
|---|---|
| `pod-security-baseline/` | Kyverno 公式 [`pod-security-vpol/baseline`](https://github.com/kyverno/policies/tree/ec478cb5996376c0d2f09520675805a8e33297c9/pod-security-vpol/baseline) の全ポリシー。**無改変**で置き、取得時の sha256 を `SHA256SUMS` に残す（`scripts/check-kyverno-policy-upstream.sh` が照合する）。除外リストは 3 環境では使わない（例外は `exceptions/` の `PolicyException`。azure/test のみリストを残す）。`kubectl debug` の ephemeral container（`pods/ephemeralcontainers` サブリソースへの UPDATE）にも当たるよう、module が同じ式で `pods/ephemeralcontainers` だけを見る `<名前>-ephemeral` を作る。元のポリシーに rule を足すと Kyverno の autogen が外れるため別にしている（module の precondition が止める）。Deny / Audit は元のポリシーの `policy_failure_actions` を継ぎ、例外は元の名前だけを指すので `-ephemeral` には効かず、`-ephemeral` を指す例外は module では足せない（`unknown_policy_exception_refs` が plan で止める）。例外で通っている Pod への `kubectl debug` は意図して閉じていて、ノード側から調べる。`kyverno test` はこのポリシーを通らないので、効いているかは apply 後に `kubectl patch --subresource=ephemeralcontainers --dry-run=server` で見る。`checks/` と `verify-image-signature`（ClusterPolicy、`kinds: Pod`）は ephemeral container に当たらない |
| `checks/` | 自作の検査（`require-labels`・`restrict-service-type`・`restrict-image-allowlist`）。除外リストは 3 環境では使わない（例外は `exceptions/` の `PolicyException`。azure/test のみリストを残す） |
| `httproute/` | HTTPRoute 向けの自作。`base_domain` が空の環境では作らない。対象 namespace はファイルの `namespaceSelector`（ラベル）で選び、除外リストは使わない |
| `kong/` | Kong のプラグイン向けの自作（`restrict-kong-plugin-override`。既定は Audit で検出するだけ）。HTTPRoute 系と違い `base_domain` が空でも作る。KongPlugin（アプリの namespace）と KongClusterPlugin（cluster）が対象なので、`namespaceSelector` も除外リストも使わない。評価に要る読み取り権限は module の ClusterRole `kyverno:view-kong-plugins` |
| `pool-workloads/` | ノードプール（app / scalar）行き namespace の requests / limits の検査（`require-resource-limits-pool-workloads`）。`node_provisioner` が null の環境では作らない。対象 namespace はファイルの `namespaceSelector`（ラベル `example.io/node-pool`）で選ぶ。同じラベルで動く MutatingPolicy 3 本は `main.tf` にある。tests はラベルを `tests/pool-workloads/values.yaml` で当てている |
| `tests/` | `kyverno test` のテスト。テストに載せた全ポリシーに、そのテストの `results` に出てくる全 `kind` で `result: fail` と `result: pass` のケースが要る。CEL の式を直接見る素の Pod と、autogen を通る Deployment の両方を置く（`scripts/check-kyverno-policy-tests.sh` が見る）。例外は、どれかのテストの `exceptions:` に載せ、`policyRefs` の各ポリシーに `result: skip` のケースを置く |
| `exceptions/` | 新型ポリシーの例外（`PolicyException`）。下の「例外」を見る |

## 適用しているポリシー

`pod-security-baseline/`・`checks/`・`httproute/`・`kong/` は **ValidatingPolicy（新型）で、既定は Audit**（下の表で旧型が「削除」の 8 本だけは旧型と同じ `Enforce`。`main.tf` の `validating_policies_enforced_by_default`）。同名の旧型 `ClusterPolicy` 8 本は以前の作業で消した。この表は `main.tf` の既定値とこのディレクトリのファイルの手書きの写しで、正は `main.tf` とファイル。ポリシーを足す・名前を変える MR では表も直す。まだ残っている旧型（下の表で「旧型」列が「あり」のもの）は `modules/kubernetes/kyverno/main.tf` に HCL で書いてあり、このディレクトリには無い。旧型の既定は `Enforce`（`verify-image-signature` だけ `Audit`）。

環境ごとの上書きは各環境の `terraform.tfvars` の `helm_charts.kyverno.policy_failure_actions` を見る。新型はポリシー名のキーを `Enforce` にすると Deny になる。既定が Audit のものは、止めたいなら環境ごとに `Enforce` と書く。既定が `Enforce` の 8 本を緩めるなら `Audit` と書く。クラスタで実際の値を見るには次を打つ。

```bash
kubectl get validatingpolicy -o custom-columns=NAME:.metadata.name,ACTIONS:.spec.validationActions
```

| ポリシー | 何をするか | 旧型 | 新型（このディレクトリ） | 作る条件 |
|---|---|---|---|---|
| `require-labels` | Pod に `app` / `team` / `env` ラベルを必須にする | 削除 | `checks/` | 常に |
| `restrict-service-type` | Service を ClusterIP に限る（LoadBalancer / NodePort は Kong を通らない公開経路になる） | 削除 | `checks/` | 常に |
| `restrict-image-allowlist` | `allowed_images` 以外のイメージの Pod を止める | 削除 | `checks/` | 常に |
| `disallow-privileged-containers` / `disallow-host-namespaces` | 特権コンテナ・hostNetwork / hostPID / hostIPC を止める | 削除 | `pod-security-baseline/`（公式） | 常に |
| `disallow-capabilities` など残り | Pod Security Standards の baseline | なし | `pod-security-baseline/`（公式） | 常に |
| `restrict-httproute-hostname` | `example.io/kong-gateway=true` の namespace の HTTPRoute の hostname を、namespace の `example.io/subdomain` が示す `<subdomain>.<base_domain>` に限る | 削除 | `httproute/` | `base_domain` が空でないとき |
| `require-httproute-auth-plugin` | `example.io/require-auth=true` の namespace の HTTPRoute に認証プラグインを残させる | 削除 | `httproute/` | 同上 |
| `require-httproute-ip-restriction` | `example.io/require-ip-restriction=true` の namespace の HTTPRoute に ip-restriction を残させる | 削除 | `httproute/` | 同上 |
| `restrict-kong-plugin-override` | 全ルート一律の検査 4 本（`bot-detection`・`injection-protection`・`request-size-limiting`・`response-transformer`）を、グローバルな KongClusterPlugin（名前は種別と同じ・`labels.global: "true"`）以外で作る設定を検出する。同じ種別を KongPlugin としてルートに付けると、Kong はルート側だけを実行し、そのルートではグローバルの検査が外れる。**Audit では PolicyReport に出るだけで、作れてしまう。** 止めるのは `policy_failure_actions` で `Enforce` にした環境だけ。見るのは CREATE / UPDATE で、ポリシーを入れる前からある KongPlugin は background の PolicyReport にだけ出る。Kubernetes API を通らない経路（Konnect のコンソールで付けたルート単位のプラグインなど）は見えない（MR の apply 後チェックで Konnect 側を見る）。対象の種別を足すときはファイルの式を直す（`apply-kong.sh` の `KONG_WAF_PLUGINS` も同じに直す。突き合わせる検査は無いので、手で揃える） | なし（新規） | `kong/` | 常に |
| `verify-image-signature` | GitLab Container Registry のイメージの Cosign 署名（keyless）を検証する | あり（`Audit`） | なし（ImageValidatingPolicy への書き換えはまだ） | 常に |
| `inject-httproute-hostname` | namespace のラベルから HTTPRoute の `hostnames` を注入する（MutatingPolicy） | なし | `main.tf` に直書き | `base_domain` が空でないとき |
| `inject-app-pool-scheduling` / `inject-scalar-pool-scheduling` | namespace のラベル `example.io/node-pool: app` / `scalar` の Pod に nodeSelector（`workload-type`）と toleration を付ける（MutatingPolicy。Pod の CREATE だけ） | 削除 | `main.tf` に直書き | `node_provisioner` が null でないとき |
| `protect-batch-from-disruption` | `example.io/node-pool` ラベル（`app` か `scalar`）のある namespace の Job / CronJob に、退避を抑止する annotation を付ける（MutatingPolicy。`node_provisioner = "karpenter"` は `karpenter.sh/do-not-disrupt: "true"`、`"cluster-autoscaler"` は `cluster-autoscaler.kubernetes.io/safe-to-evict: "false"`。スケールインによる退避だけを防ぐ。Job は CREATE だけ、CronJob は UPDATE でも付ける） | 削除 | `main.tf` に直書き | 同上 |
| `require-resource-limits-pool-workloads` | `example.io/node-pool` ラベル（`app` か `scalar`）のある namespace の Pod に requests / limits（cpu・memory）を必須にする（containers と initContainers） | 削除 | `pool-workloads/` | 同上 |

表の説明列の「止める」「必須にする」「限る」は Deny（旧型は Enforce）のときの動き。Audit のものは止めずに PolicyReport へ記録するだけ。

旧型の `ClusterPolicy` は Kyverno v1.20 で削除される。chart 3.10.0 が v1.20.0 に当たるので、`main.tf` の precondition が 3.10 以上の `chart_version` を plan で止める。旧型 8 本と、ノードプール向けの旧型 4 本は消した。ノードプール向けは新型（MutatingPolicy 3 本・ValidatingPolicy 1 本）に移した（旧名は `inject-karpenter-app-scheduling`・`inject-karpenter-scalar-scheduling`・`protect-karpenter-disruption`・`require-resource-limits-karpenter-workloads`）。`verify-image-signature`はまだ旧型なので、それが済むまで chart を上げない。

Terraform はポリシーを `kubectl apply`（prune なし）で適用するので、適用対象から外れたポリシーはクラスタに残る。旧型 8 本と、ノードプール向けの旧型 4 本は、`main.tf` の `retired_cluster_policies` にあり、`null_resource.kyverno_policies` が置き換わる apply（ポリシー・スクリプト・`chart_version` などの triggers が変わったとき）で `kubectl delete --ignore-not-found` が消す。triggers が変わらない apply ではスクリプトが走らないので、消した後に手などで作り直された旧型は残る。そのときは `terraform apply -replace='module.kubernetes_kyverno.null_resource.kyverno_policies[0]'` で再実行するか、手で消す。それ以外は次の場合に手で消す（kubectl の到達経路は各環境の手順に従う。staging は踏み台経由。`kubectl delete validatingpolicy <名前>`。旧型は `clusterpolicy`、MutatingPolicy は `mutatingpolicy`）。

- `main.tf` やこのディレクトリからポリシーを消した・名前を変えた
- `base_domain` を空にした（HTTPRoute 系の新型と `inject-httproute-hostname`、ClusterRole `kyverno:view-httproutes` が残る）
- `node_provisioner` を null に戻した（ノードプール向けの新型 4 本が残る。`kubectl delete mutatingpolicy inject-app-pool-scheduling inject-scalar-pool-scheduling protect-batch-from-disruption`、`kubectl delete validatingpolicy require-resource-limits-pool-workloads`）
- module が作る `<名前>-ephemeral` をやめた（`-ephemeral` の 10 本が残り、Deny の環境では `kubectl debug` を止め続ける。`kubectl get validatingpolicy -o name | grep -- '-ephemeral$' | xargs -r kubectl delete`）。ClusterRole `kyverno:view-pods-ephemeralcontainers`（読み取りだけ）も残るので、消すなら `kubectl delete clusterrole kyverno:view-pods-ephemeralcontainers`

## 例外

`exceptions/` の `PolicyException`（`policies.kyverno.io/v1`）は、ポリシーと同じ `kubectl apply` で入る。入れるものは環境ごとに `terraform.tfvars` の `helm_charts.kyverno.policy_exceptions` にファイル名（`.yaml` を除く）で書く。除外リスト（`system_namespaces` / `privileged_namespaces`）は namespace ごと複数のポリシーから外すので、これに置き換えて廃止した。azure/test だけ、pod_labels と例外を入れていないためリストが残っている。

- **置き場所は `kyverno` namespace だけ。** chart の `features.policyExceptions.namespace: kyverno` で、ほかの namespace の例外は無視される。対象の namespace は `matchConditions` の `object.metadata.namespace` で指す（`request.namespace` は admission にしか無く、background scan で当たらないおそれがある）。module が `metadata.namespace`・`policyRefs` の名前・ファイル名と `metadata.name` の一致・`policy_exceptions` の名前を plan で確かめる
- **その環境で動いているものの例外だけを入れる。** 例外は namespace 名とラベルで決まるので、無いツールの例外を入れると、同じ名前の namespace を作るだけで外れる。クラウドが入れる namespace も `eks-managed-namespaces` と `gke-managed-namespaces` に分けている
- **テストは 1 テスト 1 例外。** 2 件載せると、skip がどちらから来たか分からず、片方の条件が外れても skip のまま通る（`scripts/check-kyverno-policy-tests.sh` が止める）
- **直せるものは例外にしない。** ラベルが無いだけならモジュールの `pod_labels`、イメージが無いだけなら `allowed_images` で直す。例外は、本当に特権や外向きの Service が要るものに限る
- **外すポリシーと対象を絞る。** 例外はポリシー単位でかかるので、`falco` のように capability や hostPath の範囲まで条件にできるものは書く。ラベルは書く側が自由に付けられる（`monitoring`・`kong` には Argo CD の `staging` project も書ける）ので、`node-exporter`・`beyla` は image も条件にする。image にシェルがあるもの（`node-exporter`・`falco`・`chaos-daemon`）は、image で絞っても `command`（ENTRYPOINT の無い image では `args` も）を差し替えれば任意の処理を特権で動かせるので、動かす実行ファイルも chart が使うものに限る（`falco` は `-o program_output.*` で任意のコマンドが動き、`falcoctl` はフラグで取得元・書き込み先を変えられるので、どちらも `args` 全体を chart と同じものに限る）。chart を上げてそれが増えたら、例外を直さないと Pod が拒否される
- **例外の条件では塞げない経路が残る。** 環境変数・ConfigMap で渡す設定（`falco` の設定ファイル、`falcoctl` が取りに行く artifact）、`node-exporter` のフラグ（`args` は見ていない。読めるのはメトリクスの形の値だけ）、`chaos-daemon` が障害を入れる機能そのもの。`falco`・`chaos-mesh` は Argo CD の destinations に無く書けるのは Terraform だけなので受け入れている。`monitoring` に書ける Argo CD の `staging` project は、`namespaceResourceWhitelist` で Pod を持つ kind を禁じている（`modules/kubernetes/argocd/main.tf`。除外リストから外す前に入れた）
- **クラウドで違うものは例外を分ける。** `scalardb-analytics` の外向き Service は AWS が NodePort（`scalardb-analytics-nodeport`）、GCP が内部 LoadBalancer（`scalardb-analytics-internal-lb`、annotation まで条件）で、環境ごとに片方だけを選ぶ
- **annotation `example.io/issue` は必須**（module が plan で止める）。chart に依存する例外は `example.io/chart: <chart>@<version>` も書き、chart を上げる MR で `grep -r example.io/chart terraform/policies/exceptions` から見直す
- **autogen は例外にかからない。** 例外の条件は Pod にも Deployment・DaemonSet にもそのまま当たる。Pod の spec を見る条件は、`object.kind` で `spec` と `spec.template.spec` を分けて書く（`falco.yaml`）。取り出した spec は `[<式>].all(s, …)` で束縛する。`cel.*`・`math.*`・`base64.*`・`regex.*`・`proto.*` は使わない。Kyverno の webhook が PolicyException の式を検査する CEL 環境は Kubernetes の base env に変数を足しただけで、これらの拡張を含まない（[policy_exception.go](https://github.com/kyverno/kyverno/blob/v1.19.1/pkg/cel/compiler/policy_exception.go#L75-L105)）。`kyverno test` と実行時は Kyverno の環境（[env.go](https://github.com/kyverno/kyverno/blob/v1.19.1/pkg/cel/compiler/env.go#L55-L80)）で 5 つとも含むので通る。v1.19.1 の gcp/test で `cel.bind`・`math.isNaN`・`base64.encode` が拒否されることを実測した。`scripts/check-kyverno-policy-tests.sh` が 5 つをまとめて止める。chart を上げたら 2 つの環境の差を見直す。**webhook の検査は `kyverno test` では再現しない。** 検査が止めるのは 5 つの名前空間だけなので、式の書き方を変えたら `kubectl apply --dry-run=server -f <例外>` を **test のクラスタで**通してから出す。chart を上げたら同じく通し直す
- **除外リストにある namespace では効かない。** ポリシーの対象外なので、例外の出番が無い。除外リストは aws/test・aws/staging・gcp/test から廃止したので、今は除外リストが残る azure/test だけの話
- **旧型 `ClusterPolicy`（`verify-image-signature`・Karpenter 向け）には効かない。** 新型の例外は新型のポリシーにしか効かない
- **ポリシーと例外は 1 つの束で入り、どれか 1 件でも webhook に拒否されると全部止まる。** module は束をまず `kubectl apply --dry-run=server` で通し、拒否があれば本番の apply・`kubectl wait`・削除のどれも走らせない。dry-run が検査になるのは webhook が登録済みのときだけなので、その前に例外とポリシーの webhook の設定（`kyverno-cel-exception-validating-webhook-cfg`・`kyverno-policy-validating-webhook-cfg`）ができるまで最大 300 秒待つ。設定は chart ではなく Kyverno のコントローラが起動後に作るので、Kyverno を初めて入れる apply では Helm の完了より遅れうる。例外の不備で、同じ apply にあるポリシーの変更（Audit → Deny など）も入らない。ポリシーを先に通したいときは、拒否された例外をその環境の `policy_exceptions` から外して apply し（`audit_exceptions` にも同じ名前があれば、そちらも外す。残すと「policy_exceptions に入っていない」で plan が止まる）、例外は直してから戻す（外している間、その例外は消え、aws/test・aws/staging・gcp/test では対象の Pod が拒否され得る。挙動が変わらないのは、除外リストが残る azure/test でリストにある namespace だけ）。`-target` では回避しない
- **dry-run を通っても本番の apply は原子的ではない。** dry-run と本番の間に webhook が応答しなくなる（Kyverno の Pod の再起動、timeout）と、本番の apply が途中まで入って落ちる。落ちた `null_resource` は tainted になり次の apply で最初から走り直すので、原因を確かめてから同じ apply ジョブを流し直す
- **選ぶのをやめた例外は apply で消える。** `kubectl apply` は prune しないので、module が `policies/exceptions/` にあって `policy_exceptions` に無い名前を `kubectl delete` する。ファイルごと消す例外は、module の `retired_policy_exceptions` に名前を足す（全環境で消えたことを確かめてから外す）
- **免除の範囲に Audit だけで当てる（`audit_exceptions`）。** 例外は namespace 名で Pod 全体を外すので、外したものが例外を外したら何のポリシーで fail になるかは、例外が効いている間は PolicyReport に出ない（`skip` になる）。環境の `helm_charts.kyverno.audit_exceptions` に例外の名前（`eks-managed-namespaces` など、`policy_exceptions` にあるもの）を書くと、module がその例外の `policyRefs` の各ポリシーを、`matchConditions` の namespace だけに当たる写し（`<名前>-exempt-audit`）にして作る。写しは常に Audit で（`policy_failure_actions` は効かない）Pod を止めない。`failurePolicy` も写しだけ `Ignore`（元のポリシーは `Fail` のまま）にして、写しの式の評価エラーで免除の namespace の Pod 作成が拒否されないようにする（免除された Pod は、元のポリシーでは例外で skip されていて、写しで初めて評価される。評価エラー時の Kyverno の実際の挙動は未実測）。Kyverno が止まったときに免除の namespace の Pod が拒否されうるのは、元のポリシーの `Fail` によるもので、写しを足す前と変わらない（例外は Kyverno の中で評価されるので、webhook は免除の namespace の Pod も Kyverno に送る。構成からの推論で、未実測）。代わりに、写しの式が評価エラーになった Pod は通り、その Pod の写しの結果は `pass` / `fail` で残らない（`error` になるか何も出ないかは未実測）。手順 2 では、写しの `fail` が 0 件のポリシーを「違反なし」と読まず、同じ写しの `pass` が出ていることと、admission のメトリクスに `result="error"` が無いことも見る。例外は元の名前だけを指すので写しには効かず、免除された Pod も PolicyReport に `pass` / `fail` で残る。**対象は `object.metadata.namespace in ['…', …]` だけの 1 条件の例外で、policyRefs が `pod-security-baseline/` と `checks/` のものに限る**（ラベルなどの名前が混ざる式から範囲を取り違えるので、module が plan で止める）。写しを増やすと PolicyReport が増える（免除の namespace の Pod・Deployment・ReplicaSet などごと）。Kyverno の webhook は `kube-system`・`kyverno` を対象外にしているので、そこには background scan の結果だけが出る（admission では評価されない）。`audit_exceptions` から外した写し（例外の `policyRefs` から外したポリシーの写しも）は、apply の最後に module が `kubectl delete --ignore-not-found` で消す（`kubectl apply` は prune しないため。候補は `pod-security-baseline/` と `checks/` の全ポリシーの `<名前>-exempt-audit` から、今作っているものを引いたもの）。スクリプトは apply の triggers が変わったときだけ走るので、手で作り直された写しが残ったら `terraform apply -replace='module.kubernetes_kyverno.null_resource.kyverno_policies[0]'` で、その環境の `kubernetes/` 層から再実行する（backend の `TF_HTTP_*` を層と取り違えない。今作っている写しは入れ直され、`audit_exceptions` から外した写しは消える。`-exempt-audit` を `xargs kubectl delete` などで一括して消さない: 今作っている写しも消え、triggers が変わるまで戻らず観測が黙って止まる）。**範囲の namespace が `system_namespaces` / `privileged_namespaces`（除外リスト。azure/test だけに残る）と重なる例外は plan が止める**（元のポリシーが見ない namespace まで写しが評価し、偽の fail が出るため）。`audit_exceptions` を配線しているのは aws/test・aws/staging・gcp/test で、azure/test は未配線（`policy_exceptions` が空）。また `-ephemeral`（`kubectl debug` の ephemeral container）には写しが無く、観測できない（例外が元々 ephemeral を通さないため）。**PolicyReport は今ある resource の評価で、履歴ではない**ので、ノードのアップグレード時や Job でだけ現れる Pod は、見たときに居なければ出ない。手順 2 で規則を絞る前に、クラスタのアップグレードか夜間停止→起動を 1 回またいで観測し、admission のメトリクス（`policy_validation_mode="Audit"`）も並べて見る。新しい環境（staging など）に入れたら、apply 後に `kubectl get validatingpolicy | grep exempt-audit`（今ある写しの数だけ Ready）と PolicyReport の件数を確かめる。環境の `main.tf` は `audit_exceptions` を `try` で既定にせず `var.helm_charts.kyverno.audit_exceptions` を直接読む（キーを打ち間違えると plan が落ちる）ので、tfvars に必ず書く

## ノードプール向けの 4 本の対象

対象は Terraform のリストではなく、namespace のラベル `example.io/node-pool`（`app` か `scalar`）で決まる。ラベルの無い namespace には何も効かない。ラベルは貼れること自体が配置の権限なので、アプリ側のリポジトリの配布経路には通さず、Terraform（`kong`・`scalardb`・`scalardb-analytics`・`scalar-manager` の module の `node_pool`、AWS test の `apps.tf` の `node_pool`）か、Argo CD の `managedNamespaceMetadata`（`kubernetes/staging/base/apps/app-onboarding-*.yaml`）が付ける。新しいアプリを乗せる手順は `kubernetes/staging/base/onboarding/README.md`。

- キーと値（`example.io/node-pool`・`app`・`scalar`）は、module の `node_pool_label_key` / `node_pools`、`pool-workloads/` のファイル、`tests/pool-workloads/values.yaml`、各 module の `node_pool` の検査で同じにする。ファイルの selector が module とずれると plan が止める（precondition）
- 注入と退避の抑止は **JSONPatch** で書いている。issue が例にしていた `ApplyConfiguration`（`object.spec.?tolerations.orValue([]) + [...]`）は、`kyverno apply`（v1.19.1）で「Mutation has been applied successfully」と出ながら Pod を何も変えなかった（実測）。気づけない無変更になるので使っていない
- 旧型は Deployment などにも autogen で注入していたが、新型の注入は Pod の CREATE だけを見る。Deployment の `spec.template` は書き換わらない（Argo CD に差分が出なくなる）。検査（`require-resource-limits-pool-workloads`）は module が autogen を付け、Deployment の apply 時にも止める
- `kyverno test` に Deployment を載せていない。namespaceSelector を持つポリシーは、autogen の Deployment に対して元のポリシーの行を REASON `Excluded` で 1 行余分に出し、CI の `check-kyverno-test-log.sh` が落ちるため（v1.19.1 で実測）。autogen が効くかは、apply 後に次で見る
- MutatingPolicy は `kyverno test` の対象外（`policies/` に置かない）。式は `kyverno apply` で、module が出す JSON を Pod / Job / CronJob に当てて確かめた。`terraform test -test-directory=tests`（`modules/kubernetes/kyverno`）が、生成条件・ラベルの selector・annotation のキーを固定している

- MutatingPolicy 3 本は `failurePolicy: Fail`。Kyverno の webhook が応答しない間は、ラベルのある namespace の Pod と Job が作れない。旧型の ClusterPolicy も chart の既定（Fail）で同じだった。理由と replica の前提は `main.tf` の該当コメント。止まったときは、対象 namespace のラベルを外すと webhook の対象から外れる（`namespaceSelector` は API server が評価するので Kyverno が落ちていても効く。**実クラスタでは未実測**）: `kubectl label ns <ns> example.io/node-pool-`。Terraform（`node_pool`）と Argo CD（`managedNamespaceMetadata`）が貼り直すので、外している間は該当の Application の自動同期を止め、復旧後に貼り直す
- 先行 apply の集約待ちは、先に入れる ClusterRole（`-ephemeral` 用と `kyverno:view-pool-workloads`）の全 rule を `apiGroups|resources|verbs` の行ごとに照合する。`jobs` / `pods/ephemeralcontainers` のような名前だけで待つと、Kyverno の既定の集約に同じ名前が別の verbs であった場合に 1 回目で通ってしまうため。`ephemeral_containers_rbac` の rules を変えると待つ行も変わる
- `terraform test` は CI の `terraform_module_test` が `terraform/modules/**` の tftest を全部回す（`terraform/policies/**` を触る MR でも走る）。手元で先に確かめるときは、module のディレクトリで `terraform init -backend=false && terraform test`

```bash
# 検査: limits の無い Deployment をラベル付き namespace に dry-run で出して、Deny / Audit を見る
kubectl -n <ラベル付き ns> create deployment probe --image=<allowed image> --dry-run=server
```

## PolicyReport の見方

- `restrict-httproute-hostname` は、admission では `inject-httproute-hostname`（MutatingPolicy）が hostnames を直した後の値を見るので、`example.io/subdomain` のある namespace では常に `pass` になる。違うホスト名を書いた HTTPRoute を流しても拒否されず、作られたものの hostnames が割り当てサブドメインになる。拒否を確かめたいときは `kyverno apply` で評価する（3 環境で実測）。
- 新旧は `.source` で見分ける（新型 `KyvernoValidatingPolicy`、旧型 `kyverno`、MutatingPolicy `KyvernoMutatingPolicy`）。`properties["cel.validationIndex"]` は `fail` にしか付かないので件数には使わない。
- **HTTPRoute の新型は、毎時の background scan で更新されない**（Kyverno v1.19.1 で AWS test・GCP test とも実測。Pod や Service の新型は毎時更新される）。評価されるのは、ポリシー作成後の最初の 1 回と、HTTPRoute が変わったときだけ。結果の時刻が古くても、判定が古いとは限らない。
- 新型ポリシーの作成と同時に走った評価が結果なしで済むと、その HTTPRoute は結果が付かないまま残る（AWS test の `keycloak-realms` で発生）。待っても出ないので、注釈を付けて外して再評価させる。Terraform 管理のリソースなので、外すところまで続けて打つ。

```bash
kubectl -n <ns> annotate httproute <name> example.io/rescan-probe=1
kubectl -n <ns> annotate httproute <name> example.io/rescan-probe-
```

- reports-controller のメトリクス（`kyverno_validating_policy_results_total`）は件数の根拠にしない。PolicyReport に結果があるのに数えない namespace があった。

## 公式ドキュメント

- [ValidatingPolicy](https://kyverno.io/docs/policy-types/validating-policy/) / [MutatingPolicy](https://kyverno.io/docs/policy-types/mutating-policy/) / [ImageValidatingPolicy](https://kyverno.io/docs/policy-types/image-validating-policy/)
- [ClusterPolicy からの移行ガイド](https://kyverno.io/docs/guides/migration-to-cel/)（`ClusterPolicy` は v1.20 で削除される予定）
- [Policy Reports と background scan](https://kyverno.io/docs/guides/reports/)
- [`kyverno test`](https://kyverno.io/docs/kyverno-cli/reference/kyverno_test/)
- [公式ポリシー集 `kyverno/policies`](https://github.com/kyverno/policies)

## 公式ポリシーの更新

取得元は `kyverno/policies` の main `ec478cb`。`release-1.19` ブランチは `apiVersion` が非推奨の `v1alpha1` のままなので使わない。

```bash
git clone https://github.com/kyverno/policies.git /tmp/kyverno-policies
git -C /tmp/kyverno-policies checkout <commit>
rm terraform/policies/pod-security-baseline/*.yaml
cp /tmp/kyverno-policies/pod-security-vpol/baseline/*/*.yaml terraform/policies/pod-security-baseline/
(cd terraform/policies/pod-security-baseline && sha256sum *.yaml > SHA256SUMS)
```

更新したら、上の表のリンクとこの節のコミットを書き換える。公式のファイルを手で書き換えると CI が sha256 の不一致で落ちる。ルールを変えたいときはファイルを書き換えず、module の上書きか自作ポリシー（別ディレクトリ）で行う。公式でポリシーが改名・廃止されていた場合、apply はクラスタ上の旧ポリシーを消さないので `kubectl delete validatingpolicy <旧名>` を打つ。

## テスト

CI の `kyverno_policy_test` が、このディレクトリを変えた MR で回す。手元では次で回せる（版は `.gitlab-ci.yml` の `KYVERNO_CLI_VERSION` に合わせる）。

```bash
sh scripts/check-kyverno-policy-tests.sh
sh scripts/check-kyverno-policy-upstream.sh
docker run --rm -v "$PWD/terraform/policies:/w/terraform/policies" -w /w ghcr.io/kyverno/kyverno-cli:<KYVERNO_CLI_VERSION> test terraform/policies/tests --remove-color > /tmp/kyverno-test.log
sh scripts/check-kyverno-test-log.sh /tmp/kyverno-test.log
```

`namespaceSelector` で対象外になったリソースは、期待値が `fail` でも `Excluded` として合格に数えられる。CI は `Excluded` が 1 件でもあれば落とす（`scripts/check-kyverno-test-log.sh`）。HTTPRoute 系のテストは `tests/httproute/values.yaml`、ノードプール系のテストは `tests/pool-workloads/values.yaml` の namespace ラベルで当てているので、ポリシーのラベル名を変えたらここも直す。
