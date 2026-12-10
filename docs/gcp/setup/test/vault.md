# Vault の初期化と復旧（GCP Test）

> **対象環境**: GCP Test（`my-infra-test` / namespace `vault`）
>
> Terraform の Vault 認証方式の設計は [gcp-vault-terraform-auth](../../design/secrets.md)、Vault への到達方式は [gcp-vault-api-reachability](../../design/secrets.md)。

Vault の Pod と、CI が Vault にログインするための GCP auth method は、どちらも `terraform/environments/gcp/test/kubernetes` の apply が作る。一方で CI の `terraform_gcp_k8s_plan_refresh` / `terraform_gcp_k8s_apply` は、Vault に port-forward で届かないと before_script で落ちる（`VAULT_LOGIN_MODE` が `plan_refresh` / `apply` のジョブは `helm_charts.vault.enabled` に関係なく必ず確認する）。**Vault が無い状態からは CI だけでは進めないので、人が手元で apply する。**

構築スクリプト `scripts/setup-gcp-test.sh` はこの手順を自動化しない。初回構築では `init-vault` ステップが手順 1〜6 を出して待ち、終わったら GCP auth method が state に入ったかを確かめる（root token と Recovery Key をスクリプトの出力に通さないため、打つのは人）。

---

## 目次

- [この手順が要るとき](#この手順が要るとき)
- [前提](#前提)
- [1. Vault の Pod だけを立てる](#1-vault-の-pod-だけを立てる)
- [2. apply が待っている間に初期化する](#2-apply-が待っている間に初期化する)
- [3. root token で全体を apply する](#3-root-token-で全体を-apply-する)
- [4. audit log を有効にする](#4-audit-log-を有効にする)
- [5. root token を revoke する](#5-root-token-を-revoke-する)
- [6. Recovery Key を保管する](#6-recovery-key-を保管する)
- [7. KV を入れ直す（データを失った場合）](#7-kv-を入れ直すデータを失った場合)

---

## この手順が要るとき

| 状況 | やること |
|---|---|
| 初回（Vault がまだ無い） | 1 から 7 まで全部 |
| Vault のデータ（PVC）を失った | 1 から 7 まで全部。Vault は未初期化で起動し、KV も消えている（下の「Velero のバックアップについて」も読む） |
| helm release が無くなったが PVC は残っている | 1 だけ。起動後に KMS で自動 unseal されるので、2 で `vault status` が `Initialized true` なら 2 以降は不要 |
| Pod が再起動・再スケジュールされただけ | 不要。StatefulSet が同じ PVC で Pod を作り直し、KMS で自動 unseal される |

判断に迷ったら port-forward して `vault status` を見る（手順 2 のコマンド）。`Initialized true` / `Sealed false` なら CI に任せてよい。

**Velero のバックアップについて:** Velero の日次バックアップ（全 namespace が対象）には、vault namespace の PVC の PD スナップショットが入っています。このスナップショットから立てた Vault は Cloud KMS で自動 unseal され、GCP auth でログインでき、KV も本物と一致することを確認済みです（2026-10-07）。ただし、Velero の Restore で vault namespace を戻す手順（戻した後の ESO の再同期・CI のログイン・Terraform plan の差分の確認を含む）はまだありません。手順ができるまでは、データを失ったら 1〜7 で作り直します。作り直すときは手順 3 で `-var vault_consumers_enabled=false` を付けないでください（Vault を前提にする動いている release を削除します）。

---

## 前提

- 自組織のネットワークから実行する。port-forward は GKE のコントロールプレーンに届く必要があり、許可リストは許可した IP と Cloud NAT の出口 IP だけ（[kubectl-access.md](kubectl-access.md)）。
- `kubectl` が GKE に繋がる（[kubectl-access.md](kubectl-access.md) の STEP 1〜4）。
- `gcloud auth application-default login` 済み（Terraform のプロバイダーは ADC のトークンを使う）。
- `vault` CLI が手元にある。
- `terraform/environments/gcp/test/kubernetes` で `terraform init` 済み。backend と infra state の参照は環境変数で渡す（[kubernetes の README](../../../../terraform/environments/gcp/test/kubernetes/README.md)「実行手順」）。

以降のコマンドは `terraform/environments/gcp/test/kubernetes` で実行する。

---

## 1. Vault の Pod だけを立てる

素の `terraform apply` は Vault の API を叩くリソース（`module.vault` / `module.gcp_vault_auth` の `vault_*`）を含むので、Vault が無いと通らない。Pod を作る `helm_release` だけを `-target` で指定する。

```bash
terraform apply -target=module.kubernetes_vault.helm_release.this
```

`-target` は指定したリソースが依存する側だけを引き込む。`helm_release.this` は `module.vault` の output を読まないので、`vault_*` リソースは入らない。`module "kubernetes_vault"` が module 単位の `depends_on` で kyverno / kong / external-secrets の各モジュールを持っているため、それらは同じ apply に入る。

## 2. apply が待っている間に初期化する

`helm_release` は `atomic = true` / `timeout = 600` で Pod の Ready を待つ。chart 0.32.0 の readinessProbe は `vault status`（未初期化・sealed で非 0 を返す）なので、**初期化するまで Pod は Ready にならない**。10 分を過ぎると atomic でロールバックされるため、その間に別のシェルで初期化する。`svc/vault` は `publishNotReadyAddresses: true` なので、Ready でなくても port-forward で届く。

```bash
kubectl port-forward -n vault svc/vault 8200:8200
```

別のシェルで:

```bash
export VAULT_ADDR=http://localhost:8200
vault status   # Initialized が true なら init しない（init は非冪等）。手順 1 の apply が終わるのを待つだけ
vault operator init
```

seal は `gcpckms`（KMS による自動 unseal）なので unseal 操作は要らない。出力は Unseal Key ではなく **Recovery Key**（既定 5 個）と Initial Root Token。**二度と表示されない**ので、手順 6 まで手元に控えておく。

初期化が終わると自動で unseal され、Pod が Ready になって手順 1 の apply が完了する。

## 3. root token で全体を apply する

GCP auth method と role / policy はこの apply で作られる（CI が使うログイン経路そのもの）。`TF_VAR_vault_bootstrap_token` が空でないとき、Vault プロバイダーは token で認証し、GCP auth のログイン（`auth_login_gcp`）を使わない（`providers.tf`）。

```bash
# token を引数に書くとシェル履歴に残るため read で受ける
read -rs TF_VAR_vault_bootstrap_token
export TF_VAR_vault_bootstrap_token
```

**初回構築（更地）** では 2 つを `-var` で外して apply する。更地から建てる全体の順番は `./scripts/setup-gcp-test.sh list` で確認できる（k8s 層を 3 回に分けて apply する）。

```bash
terraform apply -var kong_wildcard_record_enabled=false -var vault_consumers_enabled=false
```

| `-var` | 外すもの | 外さないとどうなるか |
|---|---|---|
| `kong_wildcard_record_enabled=false` | Kong 宛てのワイルドカード A レコード | Kong が未適用なので、A レコードの precondition が plan で止める |
| `vault_consumers_enabled=false` | scalardb / scalardb-analytics / keycloak（keycloak-config-cli を含む）/ monitoring の helm release（一覧は k8s 層 `main.tf` の `local.vault_consumer_charts`） | Vault の KV と Cloud SQL のロールが空なので、atomic の release が timeout（最大 20 分）してロールバックする |

どちらも、KV とロールを入れて Kong を適用した後の素の apply（構築スクリプトの `apply-kubernetes-ci` が案内する CI の `terraform_gcp_k8s_apply`）で戻る。

**復旧（既存環境で Vault のデータを失った）** では `-var` を付けずに素の `terraform apply` にする。`vault_consumers_enabled=false` を付けると、Vault を前提にする動いている release を削除する。

port-forward は張ったままにしておく（`vault_address` の既定値は `http://localhost:8200`）。

## 4. audit log を有効にする

audit device は Terraform の管理外で、root token で 1 回だけ有効にする（CI の policy（`terraform/modules/vault/main.tf` の `vault_policy.gitlab_ci`）に `sys/audit` への権限を渡さないため）。`TF_VAR_vault_bootstrap_token` は Terraform 用の変数で `vault` CLI は読まないので、`VAULT_TOKEN` を別に設定する。

```bash
export VAULT_TOKEN="$TF_VAR_vault_bootstrap_token"
vault audit enable file file_path=/vault/data/audit.log
vault audit list
```

パスは `/vault/data/audit.log`。`terraform/charts/vault/values-gcpckms.yaml` は `auditStorage` を書いておらず chart の既定値（無効）のままで、audit log はデータと同じ PVC（`/vault/data`）に置く。`/vault/audit` は無い。

## 5. root token を revoke する

```bash
vault token revoke -self
unset VAULT_TOKEN TF_VAR_vault_bootstrap_token
```

以後は CI の `terraform_gcp_k8s_apply` が GCP auth method でログインする。root token が要るのは次にこの手順を流すときだけ。

## 6. Recovery Key を保管する

Recovery Key は Vault の外の、人の権限でしか読めない場所に置く。GCP Secret Manager の `my-infra-test-vault-recovery-keys` に入れる。この Secret は Terraform 管理外で、ESO など自動化経路の SA には読み取り権限を付けない。

初回だけ Secret を作る。

```bash
gcloud secrets create my-infra-test-vault-recovery-keys \
  --project=my-infra-test \
  --replication-policy=automatic
```

値を入れる。引数で渡すとシェル履歴とプロセス一覧に残るため、標準入力で渡す。

```bash
gcloud secrets versions add my-infra-test-vault-recovery-keys \
  --project=my-infra-test \
  --data-file=-
# 5 つの Recovery Key を 1 行 1 個で貼り付けて Ctrl+D で確定する
```

データを失って初期化し直した場合と、環境を destroy して建て直した場合（Secret は Terraform 管理外で destroy でも消えない）は、Recovery Key が新しいものに変わる。Secret は既にあるので `create` は飛ばし（打つと `ALREADY_EXISTS` で落ちる）、`versions add` で新しい値を足してから古いバージョンを無効にする。`setup-gcp-test.sh` の `init-vault` は、案内の前から有効だった版を今の Recovery Key と数えず、無効化のコマンドを案内する。

```bash
gcloud secrets versions list my-infra-test-vault-recovery-keys --project=my-infra-test
gcloud secrets versions disable <古いバージョン番号> \
  --secret=my-infra-test-vault-recovery-keys --project=my-infra-test
```

入れた版が 5 行（1 行 1 個）になっているかを、値を表示せずに確かめる。貼り付けで 2 つの鍵が 1 行につながると
版はあっても使えない（2026-10-09 に実際に起きた）。`init-vault` も同じ形を確かめて、違えば待ち直す。

```bash
gcloud secrets versions access latest --secret=my-infra-test-vault-recovery-keys --project=my-infra-test \
  | awk 'NF { n++; len[length($0)] = 1 } END { for (l in len) k++; print "lines=" n + 0, "lengths=" k + 0 }'
```

`lines=5 lengths=1` なら形は合っている。

形が違っても、貼った中身はその版に残っているので **Vault を作り直す必要は無い**。手元の控えで `versions add` をやり直し
形が違う版を無効にする。控えが無ければ、無効にする前に中身をクリップボードに取り（Recovery Key を画面とスクロールバックに出さない）
`versions add` に貼ってからつながった所で改行し、1 行 1 個にして Ctrl+D で確定する（無効にした版は `access` で読めない）。
終わったら `pbcopy < /dev/null` でクリップボードを空にする。

```bash
gcloud secrets versions access <版> --secret=my-infra-test-vault-recovery-keys --project=my-infra-test | pbcopy
```

## 7. KV を入れ直す（データを失った場合）

初期化し直した Vault の KV は空なので、ESO がシークレットを同期できない。構築スクリプトの 2 ステップをリポジトリの root から流して入れ直す（どちらも踏み台での手作業を案内する形）。

```bash
./scripts/setup-gcp-test.sh put-vault-secrets   # 登録する系統はスクリプトの VAULT_COMPONENTS（scalardb-analytics を含む）
./scripts/setup-gcp-test.sh create-db-roles     # Cloud SQL のロールのパスワードを Vault の値に揃え直す
```

`put-vault-secrets` で新しい DB パスワードを入れた場合、Cloud SQL 側のロールは古いパスワードのままなので、`create-db-roles` を必ず続けて流す（`ALTER ROLE ... PASSWORD` で Vault の値に揃える）。

**ScalarDB Analytics が有効なら、続けてデータソースを登録し直す。** データソース `app-data` には `analytics_reader` のパスワードが登録時の値のまま保存されている（カタログ DB）。
`create-db-roles` で DB 側のパスワードを揃えても、カタログ側は古い値のままで、Spark が `app-db` を読めなくなる。
`register-analytics-datasource` の案内にある `data-source unregister --cascade` で消してから、同じステップを流す（登録済みなら何もしないので、消さずに流しても直らない）。KV に何を入れるかは `put-vault-secrets` の案内に出る。
