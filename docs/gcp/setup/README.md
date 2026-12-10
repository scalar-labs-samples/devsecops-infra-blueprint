# 手順書

GCP の test 環境を作る・運用するときの手順です。環境の構築全体は `scripts/setup-gcp-test.sh` が流れを案内します（人の作業が要る所では、ここの手順を出して待ちます）。

> **検証状況**: ここの手順書のコマンドは、このリポジトリの内容で通しで実行して確かめてはいません（参照用）。値はダミーなので、自分の環境に合わせて置き換え、結果を確かめながら進めてください。

| 手順 | 内容 |
|---|---|
| [test/kubectl-access.md](test/kubectl-access.md) | GKE に接続する（踏み台・IAP） |
| [test/gitlab-runner.md](test/gitlab-runner.md) | GitLab Runner を用意する |
| [test/vault.md](test/vault.md) | Vault を初期化・復旧する |
| [domain-setup.md](domain-setup.md) | ドメインの公開と NS 委任（Cloud DNS） |

設計の理由は [設計](../design/README.md) を参照してください。
