#!/bin/bash
# spec 用の偽の GitLab（fake-gitlab.py）の起動と fixture の書き込み。spec が source する。
# 単体では実行しない。
#
# 呼び出し側が先に決めておくもの:
#   WORK   mktemp -d したディレクトリ（state と fixture をここに置く）
# このファイルが決めるもの:
#   STATE / FX / PORT / FAKE_PID、INSTANCE_CREATED などの時刻、TAGS_GCP などのタグ
# shellcheck disable=SC2034  # 呼び出し側の spec が読む

FAKE_GITLAB_PY="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/fake-gitlab.py"
STATE="${WORK}/state"
FX="${WORK}/fixture.json"
FAKE_PID=""
PORT=""

# 時刻。作成時刻の前後を表す（検査は「今のインスタンスの作成時刻以降の manager」を見る）。
INSTANCE_CREATED="2026-10-01T00:00:00Z"
AFTER="2026-10-01T00:03:00Z"
BEFORE="2026-09-30T23:00:00Z"
TAGS_GCP='["self-hosted","gcp/test"]'
TAGS_GCP_REV='["gcp/test","self-hosted"]'

# 偽の GitLab を起動する。fixture はリクエストのたびに読み直すので、spec は fx で書き換える。
start_fake() {
  mkdir -p "$STATE"
  printf '{}' > "$FX"
  rm -f "${STATE}/port"
  python3 "$FAKE_GITLAB_PY" "$FX" "$STATE" &
  FAKE_PID=$!
  # 起動を最大 5 秒待つ（port ファイルは起動後に fake-gitlab.py が書く）。
  local tries=0
  while (( tries < 50 )) && [[ ! -s "${STATE}/port" ]]; do sleep 0.1; tries=$((tries + 1)); done
  [[ -s "${STATE}/port" ]] || { echo "fake-gitlab が起動しない"; exit 1; }
  PORT="$(cat "${STATE}/port")"
}

stop_fake() {
  [[ -n "$FAKE_PID" ]] || return 0
  kill "$FAKE_PID" 2>/dev/null
  wait "$FAKE_PID" 2>/dev/null
  FAKE_PID=""
}

# fixture を書く。第 1 引数は JSON。JSON として解けなければ spec 自体が止まる
# （書き換えに失敗したまま前の fixture で後続の検査が走ると、何を見ているか分からなくなる）。
fx() {
  python3 - "$FX" "$1" <<'PYEOF' || { echo "BUG: fixture が JSON として解けない: ${1:0:80}"; exit 1; }
import json, sys
json.dump(json.loads(sys.argv[2]), open(sys.argv[1], "w"))
PYEOF
}

# runner の定義: R <project> <description> <tags JSON> [note JSON（既定 null）] [paused（既定 false）]
R() {
  printf '{"project_id": %s, "description": "%s", "tag_list": %s, "maintenance_note": %s, "paused": %s, "active": true, "status": "online"}' \
    "$1" "$2" "$3" "${4:-null}" "${5:-false}"
}

# 偽サーバーが受けた呼び出し。
calls() { cat "${STATE}/calls.log" 2>/dev/null; }
reset_gitlab_calls() { : > "${STATE}/calls.log"; }
count_calls() { grep -cE -- "$1" "${STATE}/calls.log" 2>/dev/null || true; }

# 呼び出しを 1 回だけ実行して OUT / RC に取る。同じ呼び出しに複数の検査を当てるときに使う
# （check に直接コマンドを渡すと、検査のたびに POST などの副作用が繰り返される）。
# out_has / out_lacks は spec が定義する check を使う（呼び出し側で check を先に定義しておく）。
OUT=""; RC=0
capture() { OUT="$("$@" 2>&1)"; RC=$?; }
out_has() { check "$1" 0 "$2" printf '%s\n' "$OUT"; }
out_lacks() { check "$1" 0 "!$2" printf '%s\n' "$OUT"; }
# ファイルの中に文字列が何行あるか（0 件でも 0 を返す。無いファイルも 0）。
count_in() { grep -cF -- "$1" "$2" 2>/dev/null || true; }
