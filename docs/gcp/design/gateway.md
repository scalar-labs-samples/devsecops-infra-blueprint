# API ゲートウェイと外部ロードバランサーの設計（GCP）

利用者のリクエストが GKE 上のアプリに届くまでの入口、つまり Kong（Kong Gateway Operator と Kong Konnect）と、その前段の外部ロードバランサーがどう作られているかを説明する。

## いまの構成

### 全体像

```
利用者 → Cloud DNS（*.<base_domain> の A レコード）
       → 外部パススルー NLB（L4、HTTP 80、バックエンドサービスベース）
       → Kong DataPlane（app ノード）
       → アプリ namespace の Service
```

Kong Gateway Operator（以下 KGO）は Helm で `kong` namespace に入る（`terraform/modules/kubernetes/kong`）。Gateway と DataPlane の定義は Terraform ではなく、`kubernetes/test/kong` の Kustomize を `scripts/setup-gcp-test/apply-kong.sh` が `kubectl apply -k` で適用する。Control Plane は Konnect（SaaS）で、KIC モード（`CLUSTER_TYPE_K8S_INGRESS_CONTROLLER`）で動く。アプリ namespace 所有の HTTPRoute を KIC が翻訳して DataPlane に反映する。

### Kustomize の分け方

| 層 | 場所 | 持つもの |
|---|---|---|
| base | `kubernetes/test/kong/base` | GatewayClass、Gateway（HTTP 80 のリスナー 1 つ）、GatewayConfiguration。クラウドに依らない設定 |
| component | `kubernetes/test/kong/components/*` | `konnect`（Control Plane・KonnectExtension・認証）、`plugins`、`plugins-enterprise`、`plugins-otel`、`plugins-rate-limiting` |
| overlay | `kubernetes/test/kong/overlays/gcp` | GCP 固有の差分。読む component の選択と patch |

base の GatewayConfiguration は、ingress Service を `LoadBalancer`・`externalTrafficPolicy: Local` にし、DataPlane Pod を `node-role: app` のノードに置く。Admin API（8444 番）は KIC の接続のために有効にしてあり、KGO が作る Service と NetworkPolicy によって外部には出ない。Gateway の `allowedRoutes` はラベル `example.io/kong-gateway: "true"` を持つ namespace の HTTPRoute に限る。ラベルは Terraform の namespace だけが付ける。

GCP の overlay は、以下だけを足す。

- ingress Service の annotation `cloud.google.com/l4-rbs: "enabled"`（1 行）
- `components/konnect` の読み込みと、Konnect 側の Control Plane 名 `my-infra-gcp-test`
- DataPlane の HPA（CPU 70%、1〜2 replica。app プールは Spot で最大 1 台なので、増えても同じノードに載る）
- プラグイン（`plugins`、`plugins-enterprise`、`plugins-otel`）。全ルートに掛かる `rate-limiting` は GCP では読まない

### Konnect への接続

DataPlane は、以下の連鎖を経て Konnect の Control Plane に接続する。

```
Vault（secret/test/kong の konnect_pat）
  → ClusterSecretStore vault-backend
  → ExternalSecret konnect-api-auth-secret
  → KonnectAPIAuthConfiguration
  → KonnectGatewayControlPlane
  → KonnectExtension
  → GatewayConfiguration の spec.extensions → DataPlane
```

Konnect の PAT は Vault にあり、External Secrets Operator（ESO）が Kubernetes の Secret に同期する。`spec.extensions` は base には無く、`components/konnect` の patch が足す。openid-connect や injection-protection のようなエンタープライズプラグインは、DataPlane が Konnect からライセンスを受け取ることを前提にしている。

### 適用の手順

`apply-kong.sh` は、Gateway API の CRD と `kong` namespace の存在、`_Default` ログバケットでの Kong proxy ログの除外を確かめてから、server-side の dry-run でスキーマを検証する。適用は 2 段に分かれる。

1. プラグイン（ラベル `example.io/apply-stage: plugins`）を除いて `kubectl apply -k`。Konnect の認証（`APIAuthValid`）、Control Plane（`Programmed`）、Gateway（`Accepted` と `Programmed`）、app ノード上の DataPlane Pod の Ready、ingress Service の EXTERNAL-IP を順に待つ。最後に、転送ルールが `backendService` を持つこと（バックエンドサービスベースで作られたこと）を `gcloud compute forwarding-rules list` で確かめる。
2. プラグインを含む全体を `kubectl apply -k`。KongClusterPlugin の種類を確かめ、KIC が DataPlane に設定を送って拒否されていないか（失敗した push が増え続けないか）と、Konnect への同期が拒否されていないかを、メトリクスで見る。

### ロードバランサーと DNS

- ingress Service は GKE が外部パススルー NLB（L4）にする。IP は一時的なもので、Gateway を作り直すと変わる。
- LB は Terraform の state に載らない。`gcloud compute forwarding-rules list` と `backend-services list` が棚卸しの手段である。
- Cloud DNS のゾーンは infra 層（`dns.tf`）が作る。ワイルドカード `*.<base_domain>` の A レコード（TTL 60 秒）は k8s 層が作り、アドレスは `kong-ingress-address` モジュールが ingress Service から読む。Service を 1 件に特定できない・アドレスが無いときは、precondition で理由を出して止まる。
- ゾーンには全 CA の発行を禁止する CAA レコードを置く。test は TLS を使わず、HTTP 80 の LB 経由で HTTP-01 を通されうるためである。
- LB に送信元の制限は無い。HTTPRoute が attach された時点で、DNS の委任前でも、LB の IP に Host ヘッダーを付ければ到達する。
- Kong の ingress Service は `LoadBalancer` で、Kyverno の `restrict-service-type`（アプリ namespace の Service を ClusterIP に限る）の対象外にしてある。ラベルと type で特定する PolicyException を置いている。HTTPRoute 向けには、hostname の制限、認証プラグインの維持、IP 制限の必須化のポリシーがある。

## なぜそうしたか

### Konnect 接続は component に分け、認証は Vault と ESO を通す

DataPlane を Konnect に繋ぐかどうかは、クラウドの違いではなく接続の有無の違いなので、base でも overlay の patch でもなく component にした。Konnect に繋がない overlay は、この component を読み込まなければよい。ただし、エンタープライズプラグインはライセンスを Konnect から受け取るので、繋がない overlay では使えない。

Konnect の PAT を `kubectl create secret` で手置きする案は退けた。誰も所有しない Secret ができ、`setup-gcp-test.sh` を流し直しても再現しない。Git に平文の Secret を置かず、Vault と ESO で同期するという方針からも外れる。そのため、Konnect への接続は Vault と ClusterSecretStore が立ってから成立する並びになり、上の連鎖の順に待つ。

Control Plane の名前は overlay の patch で与える。Konnect 側の名前はクラウドをまたいで一意でなければならず、同じ名前にすると別クラウドの Control Plane に相乗りしてしまう。component は名前を持たず、patch が欠けると Konnect API が受理せず適用が落ちる。

### プラグインを 2 段目で適用する

injection-protection はエンタープライズプラグインで、DataPlane がライセンスを受け取る前に設定が届くと、設定全体が拒否されうると見ている。このため、初回はプラグインを DataPlane の Ready の後に回している。拒否は apply の成否に出ないので、適用の後に KIC のメトリクスで失敗した push の増加を見る。

### ingress LB はバックエンドサービスベースの外部 L4 にする

GKE の `Service type: LoadBalancer` は、annotation が無くても外部 L4 の LB を作る。しかしそのときの既定は target pool ベースで、Google の[ドキュメント](https://docs.cloud.google.com/kubernetes-engine/docs/concepts/service-load-balancer)はバックエンドサービスベースを推奨している。バックエンドサービスベースは `cloud.google.com/l4-rbs: "enabled"` で選ぶ。この annotation は Service の作成時にしか効かず、既存の Service に足しても変換されない。ingress Service は KGO が作るので、後から直すには Gateway ごと作り直すことになる。

そこで、以下の 3 つを置いている。

- overlay に annotation を最初から入れる。annotation が無い「空の overlay」は一見きれいだが、非推奨の実装を黙って選ぶことになる。
- `scripts/check-kong-kustomize.sh` が、描画結果に annotation が残っていることを見る。patch が当たらなくても Kustomize は黙って捨てるので、apply は通り、気づくのは作り直しのときになるためである。
- `apply-kong.sh` が、LB が実際にバックエンドサービスベースで立ったかを転送ルールで確かめる。Kustomize の適用は冪等なので、2 回目以降は Service が既にあり、annotation を後から足しても効かないまま他の条件だけが満たされて「完了」になりうるためである。target pool ベースと確定したときだけ、Gateway の作り直しを案内する。認証切れなどで転送ルールを読めなかったときは、作り直しを案内しない。

内部 LB（`networking.gke.io/load-balancer-type: "Internal"`）は退けた。入口をインターネットから届かなくすると、外からの HTTP 疎通を踏み台なしに確かめられない。内部 LB は、VPC 内の Dataproc から届く ScalarDB Analytics Server にだけ使っている。

### `externalTrafficPolicy: Local`

`Cluster`（既定）だと、LB は Kong の居ないノードにも流し、ノード間の転送で SNAT されて送信元がノードの IP になる。実測では、GCP の test で 30 回中 10 回がそうなった。パススルー LB は `X-Forwarded-For` を付けないので、後から `trusted_ips` で取り戻すこともできない。その結果、`ip-restriction` が間欠的に外れる。このため、クラウドに依らない base に `Local` を置いた。

代償は、DataPlane Pod の居ないノードが LB のヘルスチェックに落ちることである。ノードが入れ替わると、バックエンドの健全性がそのぶん揺れる。

### LB を Terraform の外に置くことの帰結

LB は KGO が作る Service から GKE が作るので、Terraform の state に載らない。Gateway を消せば LB も消えるが、Service を残したままマニフェストだけを消すと課金が残る。環境を破棄するときは、`apply-kong.sh` の冒頭にある順序を守る。

1. KGO と ESO が動いているうちに Kong を消す。Konnect の Control Plane の CR を先に消して待ち、その後に overlay ごと `kubectl delete -k` する。Konnect 側の Control Plane も消える。
2. 転送ルールが消えたことを `gcloud compute forwarding-rules list` で確かめる。
3. その後で `terraform destroy` する。

先に Operator を消すと、DataPlane と ingress Service を片付ける主体が居なくなり、転送ルールと外部 IP が残って課金が続く。Konnect の CR の finalizer を外す主体も居なくなる。`components/konnect` を読む overlay に `kubectl delete -k` を使うと Konnect の Control Plane ごと消え、作り直すと ID が変わって DataPlane が 401 で繋がらなくなる。Gateway だけを作り直すときは `kubectl delete gateway kong -n kong` を使う。

IP が一時的で、Gateway の作り直しで変わるので、DNS レコードは TTL を 60 秒にしている。静的 IP は予約していない。

## 関連するコードと手順

- [kubernetes/test/kong/base/](../../../kubernetes/test/kong/base/) — GatewayClass、Gateway、GatewayConfiguration
- [kubernetes/test/kong/overlays/gcp/](../../../kubernetes/test/kong/overlays/gcp/) — annotation、Konnect の Control Plane 名、HPA、プラグインの選択
- [kubernetes/test/kong/components/konnect/](../../../kubernetes/test/kong/components/konnect/) — Konnect への接続
- [scripts/setup-gcp-test/apply-kong.sh](../../../scripts/setup-gcp-test/apply-kong.sh) — 2 段の適用、LB 方式の確認、破棄の順序
- [scripts/check-kong-kustomize.sh](../../../scripts/check-kong-kustomize.sh) — 描画結果の検査
- [terraform/modules/kubernetes/kong/](../../../terraform/modules/kubernetes/kong/) — KGO の Helm
- [terraform/modules/kubernetes/kong-ingress-address/](../../../terraform/modules/kubernetes/kong-ingress-address/) — ingress Service からの LB アドレスの取得
- [terraform/environments/gcp/test/kubernetes/main.tf](../../../terraform/environments/gcp/test/kubernetes/main.tf) — ワイルドカードの A レコードと CAA
- [terraform/environments/gcp/test/infra/dns.tf](../../../terraform/environments/gcp/test/infra/dns.tf) — Cloud DNS のゾーン
- [terraform/policies/exceptions/kong-ingress-service.yaml](../../../terraform/policies/exceptions/kong-ingress-service.yaml)、[terraform/policies/httproute/](../../../terraform/policies/httproute/) — Kyverno
- 手順書: [ドメインの公開と NS 委任](../setup/domain-setup.md)、[手順書の一覧](../setup/README.md)
