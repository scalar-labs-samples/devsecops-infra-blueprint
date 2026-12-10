#!/bin/bash
set -euo pipefail

# ============================================================
# GitLab Runner セットアップスクリプト
# ============================================================
# GCE startup-script は再起動のたびに毎回実行されるため、各ステップを冪等に実装する。
#
# 初回起動時はトークン未登録のため Runner 登録をスキップする。トークンを Secret に登録して
# VM を stop / start すると、このスクリプトが再実行されて登録が完了する（reset は使わない）。
#
# 注意: subnetwork は Cloud NAT 対象（private サブネット）に指定すること。
#   docker/gitlab-runner パッケージ取得・GitLab への登録に外部通信が必要。
#   GCP API（Secret Manager 等）は Private Google Access でカバーされる。

CONFIG_TOML=/etc/gitlab-runner/config.toml
# reset は電源断相当で実行中のジョブを落とす。相乗り後は他プロジェクトのジョブも巻き込むため、
# stop → start を案内する。
RESTART_HINT="gcloud compute instances stop ${instance_name} --zone ${zone} --project ${project_id} && gcloud compute instances start ${instance_name} --zone ${zone} --project ${project_id}"

# ============================================================
# Docker インストール（冪等: 既にインストール済みならスキップ）
# ============================================================
if ! command -v docker >/dev/null 2>&1; then
  apt-get update -y
  apt-get install -y ca-certificates curl gnupg
  install -m 0755 -d /etc/apt/keyrings
  curl -fsSL https://download.docker.com/linux/debian/gpg | gpg --dearmor -o /etc/apt/keyrings/docker.gpg
  chmod a+r /etc/apt/keyrings/docker.gpg
  echo "deb [arch=$(dpkg --print-architecture) signed-by=/etc/apt/keyrings/docker.gpg] https://download.docker.com/linux/debian $(. /etc/os-release && echo "$VERSION_CODENAME") stable" \
    | tee /etc/apt/sources.list.d/docker.list > /dev/null
  apt-get update -y
  apt-get install -y docker-ce docker-ce-cli containerd.io

  mkdir -p /etc/systemd/system/docker.service.d
  cat > /etc/systemd/system/docker.service.d/restart.conf <<EOF
[Service]
Restart=always
RestartSec=10
EOF
  systemctl daemon-reload
  systemctl enable --now docker
fi

# ============================================================
# Metadata server アクセス遮断（docker.service ExecStartPost drop-in）
# ============================================================
# GCE では 169.254.169.254 が metadata API（TCP/80）と DNS リゾルバ（UDP/53）を兼ねる。
# 宛先 IP だけで REJECT すると docker のデフォルト bridge 上のコンテナが名前解決不能になるため、
# -p tcp --dport 80 でポートを絞り metadata HTTP API のみを遮断する。
# DOCKER-USER チェーンは dockerd 起動時に作成されるため startup-script から直接叩くと
# google-startup-scripts.service と docker.service の起動順序次第でチェーン未作成のタイミングに
# 当たり set -e でスクリプトが終了する。ExecStartPost に置くことでレース条件を排除する。
mkdir -p /etc/systemd/system/docker.service.d
cat > /etc/systemd/system/docker.service.d/metadata-block.conf <<'DROPIN'
[Service]
ExecStartPost=/bin/sh -c 'iptables -C DOCKER-USER -d 169.254.169.254 -p tcp --dport 80 -j REJECT 2>/dev/null || iptables -I DOCKER-USER -d 169.254.169.254 -p tcp --dport 80 -j REJECT'
# ExecStartPost が非ゼロ終了すると docker.service は失敗扱いになり（- プレフィックスなし）、
# restart.conf の Restart=always と組み合わさって 10 秒周期の再起動ループに入る（fail-closed 設計）。
# metadata が漏れない方向に壊れるため意図通り。ループが起きた場合は iptables の状態を確認すること。
DROPIN
systemctl daemon-reload
# startup-script はブート直後に実行されるため実行中コンテナはいない。
# docker.service は Type=notify のため ExecStartPost は READY 通知後（チェーン作成後）に走る。
systemctl restart docker

# ============================================================
# GitLab Runner インストール（冪等: 指定バージョンと一致しない場合のみ再インストール）
# ============================================================
# gitlab-runner は gitlab-runner-helper-images (= 同一バージョン) に依存する。
# apt は依存側に最新候補を選んでから諦めるため、gitlab-runner だけをバージョン指定すると
# 「新しいリリースが出た後に VM を作り直した時だけ」解決不能になる時限爆弾になる。
# pin で gitlab-runner* を一括固定し、将来依存パッケージが増えても列挙不要にする。
# 毎回書き直すのは、他の apt-get 操作が Runner を昇格させないようにするためでもある。
cat > /etc/apt/preferences.d/gitlab-runner <<'PREF'
Package: gitlab-runner*
Pin: version ${gitlab_runner_version}-1
Pin-Priority: 1001
PREF

INSTALLED_RUNNER_VERSION=$(gitlab-runner --version 2>/dev/null | grep "^Version:" | awk '{print $2}' || echo "")
if [ "$INSTALLED_RUNNER_VERSION" != "${gitlab_runner_version}" ]; then
  curl -L "https://packages.gitlab.com/install/repositories/runner/gitlab-runner/script.deb.sh" | bash
  # バージョンは pin が決めるため install には書かない。--allow-downgrades は
  # gitlab_runner_version を下げた場合に必要。
  apt-get install -y --allow-downgrades gitlab-runner || \
    echo "WARN: apt-get install gitlab-runner failed" >&2

  # pin したバージョンが packages.gitlab.com から削除されていると、apt は pin を無視して
  # 黙って最新を入れ exit 0 で返す。実測して照合しないと固定したつもりで別物が動き続ける。
  INSTALLED_RUNNER_VERSION=$(gitlab-runner --version 2>/dev/null | grep "^Version:" | awk '{print $2}' || echo "")
  # このメッセージは terraform apply には出ない（startup-script は apply 完了後に VM 上で走る）。
  # 読む場所を迷わせないよう、直し方をメッセージ自体に書く。
  FIX_HINT="Set gitlab_runner.gitlab_runner_version in terraform/environments/gcp/${environment}/infra/terraform.tfvars to an available version (https://gitlab.com/gitlab-org/gitlab-runner/-/releases), terraform apply, then: $RESTART_HINT"
  if [ -z "$INSTALLED_RUNNER_VERSION" ]; then
    echo "ERROR: gitlab-runner ${gitlab_runner_version} could not be installed and no runner is present. $FIX_HINT" >&2
    exit 1
  fi
  if [ "$INSTALLED_RUNNER_VERSION" != "${gitlab_runner_version}" ]; then
    # Runner が動いてはいるので CI を止めない。ピン留めが効いていないことだけ残す。
    echo "WARN: gitlab-runner ${gitlab_runner_version} was requested but $INSTALLED_RUNNER_VERSION is installed (the pinned version is probably gone from packages.gitlab.com). $FIX_HINT" >&2
  fi
  systemctl restart gitlab-runner || true
fi

# ============================================================
# GitLab Runner 登録
# ============================================================
# VM に付与した SA が secretmanager.secretAccessor 権限を持つため gcloud auth 不要。
GCLOUD_ERR=$(mktemp)
trap 'rm -f "$GCLOUD_ERR"' EXIT

# Secret から最新バージョンを読む。失敗（Secret 不在・バージョン未登録・権限不足）は
# 終了コードで返し、gcloud のエラーは GCLOUD_ERR に残して呼び出し側がログに出せるようにする。
read_token() {
  gcloud secrets versions access latest \
    --secret="$1" \
    --project="${project_id}" 2>"$GCLOUD_ERR"
}

register_runner() {
  local secret_id="$1"
  local token

  # トークン未登録は正常なブートストラップ途中の状態なので、ここでは止めない
  # （手順: apply で Secret コンテナを作る → トークンを登録する → VM を停止・起動する）。
  # 権限不足と区別できるよう gcloud の出力をそのまま残す。
  if ! token=$(read_token "$secret_id"); then
    echo "INFO: could not read a token from secret $secret_id. Register it and restart the VM: $RESTART_HINT" >&2
    echo "INFO: gcloud said: $(tr "\n" " " < "$GCLOUD_ERR")" >&2
    return 0
  fi

  if [ -z "$token" ]; then
    echo "INFO: secret $secret_id holds an empty token. Register it and restart the VM: $RESTART_HINT" >&2
    return 0
  fi

  # 冪等判定は Runner 単位で行う。config.toml に [[runners]] があるかどうかの一括判定に
  # すると、1本でも登録済みの時点で2本目以降が永久に登録されない。glrt- トークンは
  # config.toml にそのまま書かれるため、これが Runner 1本を一意に指す値になる。
  # grep の引数に置くとトークンが ps から読めるため、照合はシェル内で完結させる。
  if [ -f "$CONFIG_TOML" ] && [[ "$(cat "$CONFIG_TOML")" == *"$token"* ]]; then
    return 0
  fi

  # --executor / --docker-image は初回登録時のみ有効（以降は config.toml が真実源）。
  # タグは glrt- トークンでは指定できず、GitLab 側の Runner 作成時に確定している。
  gitlab-runner register \
    --non-interactive \
    --url "${gitlab_url}" \
    --token "$token" \
    --limit "${runner_limit}" \
    --executor "docker" \
    --docker-image "alpine:latest" \
    --docker-privileged="false"
}

# --limit は register の引数なので、冪等判定で register をスキップした Runner には届かない。
# 按分を変えても既存エントリの上限が古いまま残るため、concurrent と同じく毎回追従させる。
sync_runner_limits() {
  local limit="$1"
  [ -f "$CONFIG_TOML" ] || return 0

  awk -v lim="$limit" '
    /^\[\[runners\]\]/ { print; print "  limit = " lim; inrunner = 1; next }
    /^\[/             { inrunner = 0 }
    inrunner && /^[[:space:]]*limit[[:space:]]*=/ { next }
    { print }
  ' "$CONFIG_TOML" > "$CONFIG_TOML.tmp" && mv "$CONFIG_TOML.tmp" "$CONFIG_TOML"
}

# IMDS 経由で SA トークンが使えるようになるまで数十秒かかることがある。1本目の読み取りで待つ。
for _ in $(seq 1 10); do
  read_token "${runner_token_secret_id}" >/dev/null 2>&1 && break
  sleep 10
done

# primary も || で受ける。set -e で落とすと、相乗り分の登録・limit と concurrent の追従・
# config.toml の権限設定・systemd の Restart=always まで丸ごと実行されない。
register_runner "${runner_token_secret_id}" || echo "ERROR: failed to register runner for ${runner_token_secret_id}. $RESTART_HINT" >&2
%{ for extra_secret_id in extra_runner_token_secret_ids ~}
# 追加分は1本失敗してもこの VM 自身の Runner を止めない（fail-open）。
register_runner "${extra_secret_id}" || echo "WARN: failed to register runner for ${extra_secret_id}" >&2
%{ endfor ~}

sync_runner_limits "${runner_limit}"

# concurrent は登録済みでも毎回追従させる（tfvars が単一の真実源）
if grep -q "^concurrent" "$CONFIG_TOML"; then
  sed -i "s/^concurrent = .*/concurrent = ${concurrent_jobs}/" "$CONFIG_TOML"
else
  sed -i "1s/^/concurrent = ${concurrent_jobs}\n/" "$CONFIG_TOML"
fi

# GitLab への一時的な到達不能で verify が失敗しても後続の systemd 設定を妨げない
gitlab-runner verify --delete || true

# config.toml にトークンが平文で入るため root と gitlab-runner ユーザーのみに絞る。
# verify --delete が config.toml を書き戻すため、権限設定はその後に行う。
if [ -f "$CONFIG_TOML" ]; then
  chmod 640 "$CONFIG_TOML"
  chown root:gitlab-runner "$CONFIG_TOML"
fi

# ============================================================
# systemd 再起動設定（冪等）
# ============================================================
mkdir -p /etc/systemd/system/gitlab-runner.service.d
cat > /etc/systemd/system/gitlab-runner.service.d/restart.conf <<EOF
[Service]
Restart=always
RestartSec=10
EOF
systemctl daemon-reload
systemctl enable --now gitlab-runner

# ============================================================
# Docker 定期クリーンアップ（dangling イメージ・停止コンテナ）
# ============================================================
apt-get install -y cron
systemctl enable --now cron
cat > /etc/cron.d/docker-cleanup <<'EOF'
# 毎日02:00 - dangling イメージ・停止コンテナを削除（ジョブのコールドスタートを最小化するため -a は使わない）
0 2 * * * root docker image prune -f && docker container prune -f && find /home/gitlab-runner -maxdepth 5 -name ".terraform" -type d -exec rm -rf {} + 2>/dev/null; true
EOF
