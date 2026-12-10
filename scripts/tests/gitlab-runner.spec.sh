#!/bin/bash
# scripts/lib/gitlab-runner.sh（実体は gitlab_runner.py）が本当に効いているかを確認する。
# 使用方法: ./scripts/tests/gitlab-runner.spec.sh
#
# 前提: GitLab は fake-gitlab.py（実物と同じ制約を再現した偽物）に向け、terraform / aws /
# gcloud 相当の格納コマンドはスタブにする。GitLab の PAT も GCP / AWS の認証も要らない。
#
# Runner の作成・格納・検査のうち、
# クラウドに依らずライブラリが受け持つ分を見る。クラウド固有の分（置き場の登録済み判定・
# インスタンスの時刻・反映の案内）は setup-test.spec.sh / setup-gcp-test.spec.sh が見る。
#
# 正常系が通るだけでは「欠けを拾うか」「前の Runner に騙されないか」が分からないので、
# どの検査も、わざと壊した入力で落ちること（陽性対照）を置いている。
set -uo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
ROOT="$(cd "${HERE}/../.." && pwd)"
LIB="${ROOT}/scripts/lib/gitlab-runner.sh"

indent() { while IFS= read -r line; do printf '       | %s\n' "$line"; done <<<"$1"; }
pass=0; fail=0
check_names=""

# check がまるごと消えても spec は「0 failed」で緑になる。実行件数を固定して検出する。
# check を増減したらこの数も更新すること。
readonly EXPECTED_CHECKS=141

# 期待どおりの終了コードと出力かを見る。want_re が "!..." なら「その文字列が出ないこと」。
# 空の正規表現は何にでもマッチするので禁止する。
check() {
  local name="$1" want_rc="$2" want_re="$3"; shift 3
  check_names+="${name}"$'\n'
  if [[ -z "$want_re" ]]; then
    printf '\033[0;31mBUG \033[0m %s: 期待出力が空。何にでもマッチするため検査にならない\n' "$name"
    fail=$((fail+1)); return
  fi
  local out rc
  out=$("$@" 2>&1); rc=$?
  local ok_rc=0 ok_re=0
  if [[ "$want_rc" == "nonzero" ]]; then (( rc != 0 )) && ok_rc=1; else (( rc == want_rc )) && ok_rc=1; fi
  # -- を必ず置く。パターンがハイフンで始まると grep がオプション扱いして、否定形が常に合格になる。
  if [[ "${want_re:0:1}" == "!" ]]; then
    grep -qE -- "${want_re:1}" <<<"$out" || ok_re=1
  else
    grep -qE -- "$want_re" <<<"$out" && ok_re=1
  fi
  if (( ok_rc && ok_re )); then
    printf '\033[0;32mPASS\033[0m %s (rc=%d)\n' "$name" "$rc"; pass=$((pass+1))
  else
    printf '\033[0;31mFAIL\033[0m %s (rc=%d, 期待 rc=%s, 期待出力 /%s/)\n' "$name" "$rc" "$want_rc" "$want_re"
    indent "$out"; fail=$((fail+1))
  fi
}

# 完全一致。
expect_eq() {
  local name="$1" want="$2" have="$3"
  check_names+="${name}"$'\n'
  if [[ "$want" == "$have" ]]; then
    printf '\033[0;32mPASS\033[0m %s\n' "$name"; pass=$((pass+1))
  else
    printf '\033[0;31mFAIL\033[0m %s\n' "$name"
    printf '       期待:\n'; indent "$want"
    printf '       実測:\n'; indent "$have"
    fail=$((fail+1))
  fi
}

# ---------------------------------------------------------------- 準備

WORK=$(mktemp -d)
STUB="${WORK}/stub"
mkdir -p "$STUB"
# shellcheck disable=SC2329  # trap EXIT から呼ぶ
cleanup() { stop_fake; rm -rf "$WORK"; }
trap cleanup EXIT

# 偽の GitLab（起動・fixture の書き込み・Runner の定義・時刻とタグの定数）。
# shellcheck source=scripts/tests/fake-gitlab.sh
source "${HERE}/fake-gitlab.sh"
start_fake

PAT_VALUE="pat-SECRET-0123456789"
# glrt- の後ろを 20 文字未満にする。20 文字以上だと Secret Detection（gitlab_runner_auth_token）が本物と見なす。
TOKEN_VALUE="glrt-FAKETOKEN-01234"
TAGS="self-hosted,gcp/test"

# curl は使わない設計。呼ばれたら記録して落とす（呼ばれていない証拠にする）。
printf '#!/bin/bash\necho "curl %%s" "$*" >> "%s/curl.log"\nexit 99\n' "$WORK" > "${STUB}/curl"
# python3 の引数を記録してから本物を実行する（PAT と token が引数に載らないことの証拠にする）。
REAL_PY="$(command -v python3)"
printf '#!/bin/bash\nprintf "%%s\\n" "$*" >> "%s/py-args.log"\nexec "%s" "$@"\n' "$WORK" "$REAL_PY" > "${STUB}/python3"
chmod +x "${STUB}/curl" "${STUB}/python3"

# 格納コマンドの偽物。引数と標準入力を別々に記録する。STORE_RC で失敗させる。
cat > "${STUB}/store" <<'EOF'
#!/bin/bash
printf '%s\n' "$*" >> "${STORE_LOG}.args"
cat > "${STORE_LOG}.stdin"
[[ "${STORE_RC:-0}" != 0 ]] && echo "store failed: ${STORE_ECHO:-}" >&2
exit "${STORE_RC:-0}"
EOF
chmod +x "${STUB}/store"
# --store-via-file 用。file:// の引数を探して、中身・権限・場所を記録する。
cat > "${STUB}/store-file" <<'EOF'
#!/bin/bash
for a in "$@"; do
  if [[ "$a" == file://* ]]; then
    f="${a#file://}"
    cp "$f" "${STORE_LOG}.copy"
    # 権限は python3 で読む（stat の書式は BSD / GNU / busybox で違う。busybox の stat -f は別の意味）。
    python3 -c 'import os, stat, sys; print(oct(stat.S_IMODE(os.stat(sys.argv[1]).st_mode))[2:])' "$f" > "${STORE_LOG}.mode"
    printf '%s' "$f" > "${STORE_LOG}.path"
  fi
done
printf '%s\n' "$*" >> "${STORE_LOG}.args"
[[ "${STORE_RC:-0}" != 0 ]] && { echo "store failed" >&2; exit "$STORE_RC"; }
exit 0
EOF
chmod +x "${STUB}/store-file"
PATH_WITH_STUBS="${STUB}:${PATH}"

# ライブラリを source して 1 つの関数を呼ぶドライバ。出力関数は両スクリプトと同名のスタブ。
cat > "${WORK}/driver.sh" <<'EOF'
#!/bin/bash
set -uo pipefail
log()  { printf '[INFO] %s\n' "$*"; }
ok()   { printf '[ OK ] %s\n' "$*"; }
warn() { printf '[WARN] %s\n' "$*" >&2; }
err()  { printf '[ERR ] %s\n' "$*" >&2; }
die()  { err "$*"; exit 1; }
DRY_RUN="${DRY_RUN:-0}"
# shellcheck source=/dev/null
source "$1"; shift
GLR_API_URL="${SPEC_API_URL-}"
GLR_PAT="${SPEC_PAT-}"
version_cb() { printf '[VER ] %s\n' "$1"; }
"$@"
EOF

# lib の関数を 1 つ叩く。`--` の前が env の上書き。
run_glr() {
  local -a over=()
  while (( $# )) && [[ "$1" != "--" ]]; do over+=("$1"); shift; done
  shift
  env -i PATH="$PATH_WITH_STUBS" HOME="$WORK" TMPDIR="$WORK" \
    SPEC_API_URL="http://127.0.0.1:${PORT}/api/v4" SPEC_PAT="$PAT_VALUE" \
    STORE_LOG="${WORK}/store" \
    ${over[@]+"${over[@]}"} bash "${WORK}/driver.sh" "$LIB" "$@"
}

# 偽サーバーの呼び出し記録に加えて、python3 の引数と格納コマンドの記録も空にする。
reset_calls() { reset_gitlab_calls; : > "${WORK}/py-args.log"; rm -f "${WORK}"/store.*; }

SPEC2="${WORK}/spec2.json"
cat > "$SPEC2" <<EOF
[{"store":"s-primary","project_id":1,"description":"gcp-test","tags":["self-hosted","gcp/test"],"primary":true},
 {"store":"s-extra","project_id":2,"description":"gcp-test","tags":["self-hosted","gcp/test"],"primary":false}]
EOF
SPEC1="${WORK}/spec1.json"
cat > "$SPEC1" <<EOF
[{"store":"s-primary","project_id":1,"description":"gcp-test","tags":["self-hosted","gcp/test"],"primary":true}]
EOF

verify() { run_glr -- glr_verify_wait "$1" "${2:-$INSTANCE_CREATED}" 0 1 version_cb; }



# ================================================================
echo "=== 1. 事前検査（PAT のスコープとプロジェクトの権限）==="

fx '{"pat":{"scopes":["api"]},"user":{"id":7},"projects":{"1":{"path":"g/p1","access_level":40},"2":{"path":"g/p2","access_level":50}}}'
check "スコープと権限が足りていれば通る" 0 "Maintainer 以上" \
  run_glr -- glr_check_access 1 2

fx '{"pat":{"scopes":["read_api"]},"user":{"id":7},"projects":{"1":{"path":"g/p1","access_level":40}}}'
check "read_api だけの PAT を弾く" nonzero "PAT のスコープに api がありません" \
  run_glr -- glr_check_access 1

fx '{"pat":{"scopes":["create_runner"]},"user":{"id":7},"projects":{"1":{"path":"g/p1","access_level":40}}}'
# create_runner は作成しかできず、続く読み取り（/user・/runners/:id）で落ちる。作る前に止める。
check "create_runner だけの PAT を弾く" nonzero "PAT のスコープに api がありません" \
  run_glr -- glr_check_access 1

# PAT を付けて送る先は https だけ（http は spec のループバックだけ）。file:// を通すと urllib がファイルを読む。
check "API の URL が file:// なら止まる" 2 "https の URL にしてください" \
  run_glr SPEC_API_URL="file:///etc" -- glr_check_access 1
check "API の URL がループバック以外の http なら止まる（PAT を平文で送らない）" 2 "https の URL にしてください" \
  run_glr SPEC_API_URL="http://gitlab.example.com/api/v4" -- glr_check_access 1

# 1 つ目は 404（メンバーでない）、2 つ目は access_level 30。1 つずつ止まらず両方を出す。
fx '{"pat":{"scopes":["api"]},"user":{"id":7},"projects":{"1":{"path":"g/p1"},"2":{"path":"g/p2","access_level":30},"3":{"path":"g/p3","access_level":40}}}'
capture run_glr -- glr_check_access 1 2 3
expect_eq "権限不足があると非 0 で止まる" "1" "$RC"
out_has "メンバーでない（404）プロジェクトも権限不足として列挙する" "g/p1.*メンバーではありません"
out_has "access_level が 30 のプロジェクトも列挙する（1 つずつ止まらない）" "g/p2.*access_level が 30"
out_lacks "権限が足りているプロジェクトは列挙しない" "g/p3"

# 404 は「権限不足」として数えるが、401 や 5xx は原因が別なので列挙を中断して止まる。
fx '{"pat":{"scopes":["api"]},"user":{"id":7},"projects":{"1":{"path":"g/p1","access_level":40},"2":{"path":"g/p2","access_level":40},"3":{"path":"g/p3","access_level":40}},"fail":{"GET /projects/2/members/all/7":401}}'
reset_calls
capture run_glr -- glr_check_access 1 2 3
expect_eq "401 では非 0（2 は権限不足でなくエラー）" "2" "$RC"
out_has "401 の原因（HTTP 401）を出す" "HTTP 401"
expect_eq "401 で止まったら、後ろのプロジェクトは引かない" "0" "$(count_calls 'members/all/7' | head -1 | awk '{print ($1>=3)?1:0}')"

# --dry-run では GitLab を叩かない（PAT が無い・権限が足りない環境でも手順の流れを確かめられる）。
fx '{"pat":{"scopes":["read_api"]},"user":{"id":7},"projects":{}}'
reset_calls
capture run_glr DRY_RUN=1 -- glr_check_access 1 2
expect_eq "--dry-run の事前検査は 0 で終わる（スコープ不足の PAT でも）" "0" "$RC"
out_has "--dry-run の事前検査は何をするかを表示する" "PAT のスコープとプロジェクトの権限を確認する"
expect_eq "--dry-run の事前検査は GitLab を 1 回も叩かない" "0" "$(grep -c . "${STATE}/calls.log")"

# 手動モードの案内に出す表示名。パスを引けなくても ID だけは出す。
fx '{"projects":{"1":{"path":"g/p1","access_level":40}}}'
check "プロジェクトの表示名はパスと ID" 0 "g/p1（ID 1）" \
  run_glr -- glr_project_label 1
check "パスを引けなくても ID だけは出す（案内のために止まらない）" 0 "^ID 9$" \
  run_glr -- glr_project_label 9

# ================================================================
echo
echo "=== 2. Runner の作成・格納・巻き戻し ==="

CREATE_FX='{"create":{"id":101,"token":"'"$TOKEN_VALUE"'","status":201}}'
fx "$CREATE_FX"
reset_calls
capture run_glr -- glr_create_runner 2 "$TAGS" gcp-test s-extra -- store put --name s-extra
expect_eq "作成に成功すると 0" "0" "$RC"
out_has "作った Runner の id を出す" "created id=101 project=2"
expect_eq "POST の本文（プロジェクト・タグ・run_untagged=false・description・置き場の名前）" \
  'POST /user/runners pat=1 body={"description": "gcp-test", "maintenance_note": "setup スクリプトが作成。置き場: s-extra", "project_id": 2, "run_untagged": false, "runner_type": "project_type", "tag_list": ["self-hosted", "gcp/test"]}' \
  "$(grep '^POST /user/runners' "${STATE}/calls.log")"
expect_eq "token は格納コマンドの標準入力にだけ渡る（末尾に改行なし）" "$TOKEN_VALUE" "$(cat "${WORK}/store.stdin")"
expect_eq "格納コマンドの引数に token が載らない" "0" "$(count_in "$TOKEN_VALUE" "${WORK}/store.args")"
expect_eq "python3 の引数に token が載らない" "0" "$(count_in "$TOKEN_VALUE" "${WORK}/py-args.log")"
expect_eq "python3 の引数に PAT が載らない（環境変数で渡る）" "0" "$(count_in "$PAT_VALUE" "${WORK}/py-args.log")"
out_lacks "token を標準出力・標準エラーに出さない" "glrt-FAKETOKEN"
expect_eq "curl を呼ばない" "no" "$([[ -e "${WORK}/curl.log" ]] && echo yes || echo no)"

fx "$CREATE_FX"
reset_calls
capture run_glr -- glr_create_runner 2 "$TAGS" gcp-test s-extra \
  --store-json-field Value --store-json-base '{"Name":"/x/y","Type":"SecureString"}' -- store ssm
expect_eq "格納コマンドが JSON を読む場合、token は指定のキーに入って標準入力から渡る" \
  '{"Name": "/x/y", "Type": "SecureString", "Value": "'"$TOKEN_VALUE"'"}' \
  "$(cat "${WORK}/store.stdin")"
expect_eq "JSON の格納でも引数に token が載らない" "0" "$(count_in "$TOKEN_VALUE" "${WORK}/store.args")"

# 標準入力を読めない格納コマンド（aws ssm put-parameter --cli-input-json）向けに、一時ファイルで渡す。
VIA_FILE_ARGS=(--store-json-field Value --store-json-base '{"Name":"/x/y","Type":"SecureString"}' --store-via-file)
fx "$CREATE_FX"
reset_calls
capture run_glr -- glr_create_runner 2 "$TAGS" gcp-test s-extra "${VIA_FILE_ARGS[@]}" -- store-file ssm --cli-input-json @@FILE@@
expect_eq "一時ファイルで渡す方式でも作成に成功すると 0" "0" "$RC"
expect_eq "一時ファイルには JSON で token が入っている" \
  '{"Name": "/x/y", "Type": "SecureString", "Value": "'"$TOKEN_VALUE"'"}' "$(cat "${WORK}/store.copy")"
expect_eq "一時ファイルの権限は 600" "600" "$(cat "${WORK}/store.mode")"
expect_eq "一時ファイルは格納の後に消える" "no" "$([[ -e "$(cat "${WORK}/store.path")" ]] && echo yes || echo no)"
expect_eq "引数に載るのは一時ファイルのパスだけ（token は載らない）" "0" "$(count_in "$TOKEN_VALUE" "${WORK}/store.args")"
expect_eq "目印（@@FILE@@）が file://<パス> に置き換わっている" "1" "$(count_in "--cli-input-json file://" "${WORK}/store.args")"

fx "$CREATE_FX"
reset_calls
capture run_glr STORE_RC=1 -- glr_create_runner 2 "$TAGS" gcp-test s-extra "${VIA_FILE_ARGS[@]}" -- store-file ssm --cli-input-json @@FILE@@
expect_eq "一時ファイルで渡す方式で格納に失敗したら非 0" "1" "$RC"
expect_eq "格納に失敗しても一時ファイルは消える（token を残さない）" "no" "$([[ -e "$(cat "${WORK}/store.path")" ]] && echo yes || echo no)"
expect_eq "格納に失敗したら Runner を削除する（一時ファイル方式でも）" "1" "$(count_calls 'DELETE /runners token_matches_created=1')"

# 目印が無いと token を渡せない。Runner を作ってから気づくと、使えない Runner が残る。
fx "$CREATE_FX"
reset_calls
capture run_glr -- glr_create_runner 2 "$TAGS" gcp-test s-extra --store-via-file -- store-file ssm --cli-input-json /tmp/nothing
expect_eq "--store-via-file で目印が無ければ 2 で止まる" "2" "$RC"
out_has "目印が要ることを理由に出す" "@@FILE@@ が要ります"
expect_eq "目印が無ければ Runner を作らない（残さない）" "0" "$(count_calls '^POST /user/runners')"

# 格納に失敗したら、その Runner 自身の token で DELETE して GitLab 側を巻き戻す。
fx "$CREATE_FX"
reset_calls
capture run_glr STORE_RC=1 -- glr_create_runner 2 "$TAGS" gcp-test s-extra -- store put
expect_eq "格納に失敗したら非 0" "1" "$RC"
expect_eq "格納に失敗したら、作った Runner を自身の token で削除する" "1" \
  "$(count_calls 'DELETE /runners token_matches_created=1 pat=0')"
out_has "削除したことを伝える" "Runner（id 101）を削除しました"

# 格納コマンドが標準エラーに token を出しても、そのまま表示しない。
fx "$CREATE_FX"
reset_calls
capture run_glr STORE_RC=1 STORE_ECHO="$TOKEN_VALUE" -- glr_create_runner 2 "$TAGS" gcp-test s-extra -- store put
out_lacks "格納コマンドのエラー出力に token が混ざっても伏せる" "glrt-FAKETOKEN"
out_has "伏せた箇所が分かる" '\*\*\*\*'

# 削除まで失敗したら、残った Runner の id を出して止まる（人が消す）。
fx '{"create":{"id":101,"token":"'"$TOKEN_VALUE"'","status":201},"delete_status":500}'
reset_calls
capture run_glr STORE_RC=1 -- glr_create_runner 2 "$TAGS" gcp-test s-extra -- store put
expect_eq "削除にも失敗したら非 0" "1" "$RC"
out_has "削除にも失敗したことと id を出す" "id 101）の削除にも失敗"

# 応答に glrt- の token が無いときは格納コマンドを呼ばない。
fx '{"create":{"id":101,"token":"not-a-runner-token","status":201}}'
reset_calls
capture run_glr -- glr_create_runner 2 "$TAGS" gcp-test s-extra -- store put
expect_eq "token の形が違う応答では非 0" "1" "$RC"
expect_eq "token の形が違う応答では格納コマンドを呼ばない" "no" "$([[ -e "${WORK}/store.args" ]] && echo yes || echo no)"

fx '{"create":{"status":403,"message":"403 Forbidden"}}'
reset_calls
capture run_glr -- glr_create_runner 2 "$TAGS" gcp-test s-extra -- store put
expect_eq "作成 API が 403 なら非 0" "2" "$RC"
out_has "作成 API の HTTP ステータスと message を出す" "HTTP 403: 403 Forbidden"
expect_eq "作成 API が失敗したら格納コマンドを呼ばない" "no" "$([[ -e "${WORK}/store.args" ]] && echo yes || echo no)"

fx "$CREATE_FX"
reset_calls
capture run_glr DRY_RUN=1 -- glr_create_runner 2 "$TAGS" gcp-test s-extra -- store put
expect_eq "--dry-run では GitLab に何も作らない" "0" "$(count_calls 'POST /user/runners')"
expect_eq "--dry-run は 0 で終わる" "0" "$RC"

# ================================================================
echo
echo "=== 3. 検査（プロジェクトごと・前の Runner に騙されない）==="

# 既定の健全な状態。type を付けないとインスタンス Runner（id 999、同じ description）が混ざり、
# 個別取得が 404 になって NG になる。つまり type=project_type を付けているかもここで見ている。
healthy() {
  fx '{"page_size":100,"instance_runners":[{"id":999,"description":"gcp-test","status":"online"}],
       "runners":{"11":'"$(R 1 gcp-test "$TAGS_GCP")"',"12":'"$(R 2 gcp-test "$TAGS_GCP")"'},
       "managers":{"11":[{"system_id":"a","created_at":"'"$AFTER"'","status":"online","version":"19.4.1","contacted_at":"'"$BEFORE"'"}],
                   "12":[{"system_id":"b","created_at":"'"$AFTER"'","status":"online","version":"19.4.1","contacted_at":"'"$BEFORE"'"}]}}'
}
healthy
reset_calls
capture verify "$SPEC2"
expect_eq "全プロジェクトで揃っていれば 0" "0" "$RC"
out_has "primary のプロジェクトが OK" "\[ OK \] project=1 store=s-primary"
out_has "相乗りのプロジェクトも OK" "\[ OK \] project=2 store=s-extra"
out_has "manager の版を報告関数に渡す" "\[VER \] 19.4.1"
out_lacks "古い Runner が無ければ一覧を出さない" "古い Runner"
expect_eq "一覧は type=project_type で取る（インスタンス Runner を混ぜない）" "0" \
  "$(count_calls 'GET /projects/[0-9]+/runners type= ')"
out_has "contacted_at が検査の前でも（ジョブの来ない健全な Runner でも）落ちない" "\[ OK \] project=2"

# GitLab は version を持たない manager に null を返す。python の print は None という文字列を出し、
# 呼び出し側の空判定を素通りして「実測 None」という誤った不一致警告になる。
fx '{"runners":{"11":'"$(R 1 gcp-test "$TAGS_GCP")"'},
     "managers":{"11":[{"system_id":"a","created_at":"'"$AFTER"'","status":"online","version":null}]}}'
capture verify "$SPEC1"
out_lacks "version が null でも None という文字列にしない" "None"
out_has "version が null なら空文字を報告関数に渡す" "^\[VER \] $"

# 陽性対照: primary は条件を満たし、相乗りのプロジェクトは Runner が 0 本。今回の不具合そのもの。
fx '{"runners":{"11":'"$(R 1 gcp-test "$TAGS_GCP")"'},
     "managers":{"11":[{"system_id":"a","created_at":"'"$AFTER"'","status":"online","version":"19.4.1"}]}}'
capture verify "$SPEC2"
expect_eq "相乗りの Runner が 0 本なら非 0（primary だけ緑にしない）" "1" "$RC"
out_has "欠けたプロジェクトを名指しする" "\[ERR \] project=2 store=s-extra Runner が居ません"
out_has "揃っているプロジェクトは OK のまま出す" "\[ OK \] project=1"

# 陽性対照（前の Runner に騙されない 1）: 最大 id の Runner X に manager が無く、
# 小さい id の前の Runner Y が今のインスタンスより後の online な manager を持つ。
fx '{"runners":{"11":'"$(R 1 gcp-test "$TAGS_GCP")"',"12":'"$(R 2 gcp-test "$TAGS_GCP")"',"22":'"$(R 2 gcp-test "$TAGS_GCP")"'},
     "managers":{"11":[{"system_id":"a","created_at":"'"$AFTER"'","status":"online"}],
                 "12":[{"system_id":"b","created_at":"'"$AFTER"'","status":"online"}],"22":[]}}'
capture verify "$SPEC1"
expect_eq "（対照）primary だけなら通る" "0" "$RC"
capture verify "$SPEC2"
expect_eq "最大 id の Runner に manager が無ければ、前の Runner が online でも非 0" "1" "$RC"
out_has "選んだ Runner の id（22）を示す" "Runner（id 22）"

# 陽性対照（前の Runner に騙されない 2）: manager が今のインスタンスより前に作られている。
fx '{"runners":{"11":'"$(R 1 gcp-test "$TAGS_GCP")"'},
     "managers":{"11":[{"system_id":"a","created_at":"'"$BEFORE"'","status":"online"}]}}'
capture verify "$SPEC1"
expect_eq "online でも、manager が今のインスタンスより前なら非 0（online だけで見ない）" "1" "$RC"
out_has "manager 件数と最新の created_at を出す" "manager 1 件、最新の created_at: ${BEFORE}"

fx '{"runners":{"11":'"$(R 1 gcp-test "$TAGS_GCP")"'},
     "managers":{"11":[{"system_id":"a","created_at":"'"$AFTER"'","status":"stale"}]}}'
capture verify "$SPEC1"
expect_eq "manager が online でなければ非 0" "1" "$RC"

# 時刻は文字列でなく時刻として比べる。
#  (a) 文字列順では「前」だが時刻としては「後」: instance T15:30Z（+09:00 表記）、manager 09-30T20:00Z
fx '{"runners":{"11":'"$(R 1 gcp-test "$TAGS_GCP")"'},
     "managers":{"11":[{"system_id":"a","created_at":"2026-09-30T20:00:00Z","status":"online"}]}}'
capture verify "$SPEC1" "2026-10-01T00:30:00+09:00"
expect_eq "オフセット付きの作成時刻でも、時刻として後なら 0（文字列順では前に見える組）" "0" "$RC"
#  (b) 文字列順では「後」だが時刻としては「前」: instance 10-01T07:00Z（-07:00 表記）、manager 10-01T05:00Z
fx '{"runners":{"11":'"$(R 1 gcp-test "$TAGS_GCP")"'},
     "managers":{"11":[{"system_id":"a","created_at":"2026-10-01T05:00:00Z","status":"online"}]}}'
capture verify "$SPEC1" "2026-10-01T00:00:00-07:00"
expect_eq "時刻として前なら非 0（文字列順では後に見える組）" "1" "$RC"
EPOCH="$(python3 -c 'import calendar,time; print(calendar.timegm(time.strptime("2026-10-01T00:00:00","%Y-%m-%dT%H:%M:%S")))')"
healthy
capture verify "$SPEC2" "$EPOCH"
expect_eq "作成時刻が epoch 秒でも同じ判定になる" "0" "$RC"
capture verify "$SPEC2" "yesterday"
expect_eq "解けない時刻は 2 で止まる（待たない）" "2" "$RC"
out_has "解けない時刻の値を出す" "時刻を解けません: 'yesterday'"
capture verify "$SPEC2" "2026-10-01T00:00:00"
expect_eq "オフセットの無い時刻は解釈を決められないので 2 で止まる" "2" "$RC"

# タグは集合として比べる。一覧の並びは Runner ごとに違う。
fx '{"runners":{"11":'"$(R 1 gcp-test "$TAGS_GCP_REV")"'},
     "managers":{"11":[{"system_id":"a","created_at":"'"$AFTER"'","status":"online"}]}}'
capture verify "$SPEC1"
expect_eq "tag_list の並びが逆でも対応する Runner に選ばれる" "0" "$RC"
fx '{"runners":{"11":'"$(R 1 gcp-test '["gcp/test"]')"'},
     "managers":{"11":[{"system_id":"a","created_at":"'"$AFTER"'","status":"online"}]}}'
capture verify "$SPEC1"
expect_eq "タグが足りない Runner は対応する Runner に選ばれない" "1" "$RC"
fx '{"runners":{"11":'"$(R 1 other-desc "$TAGS_GCP")"'},
     "managers":{"11":[{"system_id":"a","created_at":"'"$AFTER"'","status":"online"}]}}'
capture verify "$SPEC1"
expect_eq "description が違う Runner は対応する Runner に選ばれない" "1" "$RC"

# 一覧が複数ページでも、project runner を全ページから拾う。
fx '{"page_size":1,"instance_runners":[{"id":999,"description":"gcp-test","status":"online"}],
     "runners":{"13":'"$(R 2 other-desc "$TAGS_GCP")"',"14":'"$(R 2 gcp-test "$TAGS_GCP")"',"11":'"$(R 1 gcp-test "$TAGS_GCP")"'},
     "managers":{"11":[{"system_id":"a","created_at":"'"$AFTER"'","status":"online"}],
                 "14":[{"system_id":"b","created_at":"'"$AFTER"'","status":"online"}]}}'
reset_calls
capture verify "$SPEC2"
expect_eq "2 ページ目にある Runner も拾う" "0" "$RC"
expect_eq "ページ送り（page=2）を辿っている" "1" "$(count_calls 'GET /projects/2/runners type=project_type page=2')"

# paused な Runner は online と表示されてもジョブを取らない。
fx '{"runners":{"11":'"$(R 1 gcp-test "$TAGS_GCP" null true)"'},
     "managers":{"11":[{"system_id":"a","created_at":"'"$AFTER"'","status":"online"}]}}'
capture verify "$SPEC1"
expect_eq "paused な Runner は待っても直らない（2）" "2" "$RC"
out_has "paused を理由に出す" "paused"
out_has "paused なら一時停止の解除を案内する" "一時停止を解除"
# 待ちの中でも paused なら待たずに 2 で止まり、どのプロジェクトがなぜ落ちたかを出す。
capture run_glr -- glr_verify_wait "$SPEC1" "$INSTANCE_CREATED" 6 1 version_cb
expect_eq "待ちの中でも paused なら 2 で止まる" "2" "$RC"
out_lacks "paused では待機しない" "待機中"
out_has "2 で止まるときも、プロジェクトごとの理由を出す" "Runner id 11 が paused です"

# GitLab API を読めないときは通さない。
healthy
fx '{"fail":{"GET /projects/2/runners":502}}'
capture verify "$SPEC2"
expect_eq "API が 502 なら非 0（読めないので通す、にしない）" "1" "$RC"
out_has "API を読めなかったことを出す" "GitLab API を読めません"

# 待っても直らない失敗（PAT の失効・権限不足・見えないプロジェクト）は 2 で止める。1 にすると上限まで
# 待ってから、原因をインスタンス側（起動スクリプト・タグ）と取り違えて案内する。
fx '{"fail":{"GET /projects/2/runners":403}}'
capture verify "$SPEC2"
expect_eq "API が 403 なら 2 で止まる（待たない）" "2" "$RC"
out_has "403 は PAT の権限を確かめるよう案内する" "Maintainer 以上でない"
fx '{"fail":{"GET /projects/2/runners":401}}'
capture verify "$SPEC2"
expect_eq "API が 401 なら 2 で止まる（PAT の失効）" "2" "$RC"
fx '{"fail":{"GET /projects/2/runners":404}}'
capture verify "$SPEC2"
expect_eq "プロジェクトの一覧が 404 なら 2 で止まる" "2" "$RC"
# Runner の個別取得の 404 は一覧と取得の間に消えただけのことがある。待てば変わりうる側。
fx '{"runners":{"11":'"$(R 1 gcp-test "$TAGS_GCP")"'},"fail":{"GET /runners/11":404}}'
capture verify "$SPEC1"
expect_eq "Runner の個別取得の 404 は 1（待てば変わりうる）" "1" "$RC"
fx '{"fail":{"GET /projects/2/runners":403}}'
capture run_glr -- glr_verify_wait "$SPEC2" "$INSTANCE_CREATED" 6 1 version_cb
expect_eq "待ちの中でも 403 なら 2 で止まる" "2" "$RC"
out_lacks "403 では待機しない" "待機中"

printf '[]' > "${WORK}/spec0.json"
capture verify "${WORK}/spec0.json"
expect_eq "検査対象が 0 件なら 2 で止まる（空のまま合格にしない）" "2" "$RC"
out_has "0 件を理由に出す" "検査対象が 0 件"

# 対応する Runner は maintenance_note ではなく最大 id で選ぶ。
# 手動モードで入れ直すと、新しい Runner の note は空で、置き場を名指しする前の Runner（小さい id）が残る。
fx '{"runners":{"12":'"$(R 2 gcp-test "$TAGS_GCP" '"setup スクリプトが作成。置き場: s-extra"')"',"22":'"$(R 2 gcp-test "$TAGS_GCP")"',
                "11":'"$(R 1 gcp-test "$TAGS_GCP")"'},
     "managers":{"11":[{"system_id":"a","created_at":"'"$AFTER"'","status":"online"}],
                 "22":[{"system_id":"b","created_at":"'"$AFTER"'","status":"online"}],
                 "12":[{"system_id":"c","created_at":"'"$AFTER"'","status":"online"}]}}'
capture verify "$SPEC2"
expect_eq "note が空の最大 id の Runner が選ばれる（note の名指しで選ばない）" "0" "$RC"
out_has "選ばれなかった前の Runner（id 12）を古い Runner として出す" "古い Runner があります（project=2 store=s-extra ids=12）"
# 別の置き場を名指しする Runner は、最大 id でも除く。
fx '{"runners":{"12":'"$(R 2 gcp-test "$TAGS_GCP")"',"22":'"$(R 2 gcp-test "$TAGS_GCP" '"setup スクリプトが作成。置き場: some-other-store"')"',
                "11":'"$(R 1 gcp-test "$TAGS_GCP")"'},
     "managers":{"11":[{"system_id":"a","created_at":"'"$AFTER"'","status":"online"}],
                 "12":[{"system_id":"b","created_at":"'"$AFTER"'","status":"online"}],"22":[]}}'
capture verify "$SPEC2"
expect_eq "別の置き場を名指しする Runner は、最大 id でも選ばれない" "0" "$RC"
out_lacks "別の置き場の Runner を古い Runner に数えない" "ids=.*22"

# 古い Runner の一覧: 成立したときだけ、置き場の token に対応する Runner 以外を出す。
fx '{"runners":{"11":'"$(R 1 gcp-test "$TAGS_GCP")"',"12":'"$(R 2 gcp-test "$TAGS_GCP")"',"22":'"$(R 2 gcp-test "$TAGS_GCP")"',
                "32":'"$(R 2 gcp-test "$TAGS_GCP")"',"42":'"$(R 2 other-desc "$TAGS_GCP")"'},
     "managers":{"11":[{"system_id":"a","created_at":"'"$AFTER"'","status":"online"}],
                 "32":[{"system_id":"b","created_at":"'"$AFTER"'","status":"online"}]}}'
capture verify "$SPEC2"
expect_eq "同じプロジェクト・description・タグの Runner が 3 本あっても、最大 id が登録されていれば 0" "0" "$RC"
out_has "最大 id 以外の 2 本を古い Runner として出す" "古い Runner があります（project=2 store=s-extra ids=12,22）"
out_lacks "description が違う Runner は古い Runner に数えない" "ids=.*42"
out_has "削除はしない（人に任せる）ことを伝える" "スクリプトは消しません"

fx '{"runners":{"11":'"$(R 1 gcp-test "$TAGS_GCP")"',"12":'"$(R 2 gcp-test "$TAGS_GCP")"',"22":'"$(R 2 gcp-test "$TAGS_GCP")"'},
     "managers":{"11":[{"system_id":"a","created_at":"'"$AFTER"'","status":"online"}],
                 "12":[{"system_id":"b","created_at":"'"$AFTER"'","status":"online"}],"22":[]}}'
capture verify "$SPEC2"
expect_eq "成立しないプロジェクトでは古い Runner の一覧を出さない（健全な Runner を古いと言わない）" "1" "$RC"
out_lacks "成立しないときは STALE を出さない" "STALE"
# bash 側は失敗時に STALE 行を表示しないので、python3 の出力を直接見ないと、
# 成立しないプロジェクトで一覧を出す退行が spec から見えない。
capture run_glr -- glr_py verify --spec "$SPEC2" --instance-created "$INSTANCE_CREATED"
out_lacks "（python3 の出力）成立しないプロジェクトでは STALE 行を出さない" "^STALE"

# 待ちの中で状態が変わったら、時間内に成立する。
fx '{"runners":{"11":'"$(R 1 gcp-test "$TAGS_GCP")"'},"managers":{"11":[]}}'
( sleep 1.5; fx '{"runners":{"11":'"$(R 1 gcp-test "$TAGS_GCP")"'},"managers":{"11":[{"system_id":"a","created_at":"'"$AFTER"'","status":"online"}]}}' ) &
FIXER=$!
capture run_glr -- glr_verify_wait "$SPEC1" "$INSTANCE_CREATED" 6 1 version_cb
# 引数なしの wait は背景の偽サーバーまで待って止まらない。fixture を書き換える子だけを待つ。
wait "$FIXER"
expect_eq "待っている間に登録されれば 0" "0" "$RC"
out_has "待機中であることを出す" "待機中"

# 版の照合。ずれても警告に留める（Runner 自体は動く）が、実測が空のときに「一致」と言ってはいけない。
check "版が一致していれば一致と報告する" 0 "一致しています" \
  run_glr -- glr_report_version_match 1.2.3 1.2.3
check "版がずれていたら警告する" 0 "違います" \
  run_glr -- glr_report_version_match 9.9.9 1.2.3
check "版を取得できなければ一致と言わない" 0 '!一致しています' \
  run_glr -- glr_report_version_match "" 1.2.3
check "版を取得できなければ取得できなかったと言う" 0 "取得できませんでした" \
  run_glr -- glr_report_version_match "" 1.2.3

# ================================================================
echo
echo "=== 4. 時刻の比較（置き場の書き込み時刻とインスタンスの時刻）==="

check "ISO 8601 の後ろ側が新しければ 0" 0 "^$" \
  run_glr -- glr_time_after "2026-10-01T00:00:01Z" "2026-10-01T00:00:00Z"
check "epoch 秒と ISO 8601 を混ぜて比べられる" 0 "^$" \
  run_glr -- glr_time_after "$((EPOCH + 1))" "2026-10-01T00:00:00Z"
check "文字列順では前でも時刻として後なら 0" 0 "^$" \
  run_glr -- glr_time_after "2026-09-30T20:00:00Z" "2026-10-01T00:30:00+09:00"
check "時刻として前なら 1" 1 "^$" \
  run_glr -- glr_time_after "2026-10-01T05:00:00Z" "2026-10-01T00:00:00-07:00"
check "解けない時刻は 2 で止まる" 2 "時刻を解けません" \
  run_glr -- glr_time_after "not-a-time" "2026-10-01T00:00:00Z"

check "書き込みの方が新しい置き場だけを列挙する" 1 "^s-new$" \
  run_glr -- glr_stores_newer_than "2026-10-01T00:00:00Z" "s-old=2026-09-30T00:00:00Z" "s-new=2026-10-01T00:00:05Z"
check "どれも新しくなければ 0（何も出さない）" 0 "^$" \
  run_glr -- glr_stores_newer_than "2026-10-01T00:00:00Z" "s-old=2026-09-30T00:00:00Z"
check "置き場の時刻が epoch 秒でも比べられる" 1 "^s-new$" \
  run_glr -- glr_stores_newer_than "2026-10-01T00:00:00Z" "s-new=$((EPOCH + 5))"

# ================================================================
echo
echo "=== 5. tfvars の読み方（terraform console）==="

CFG_DIR="${WORK}/infra"; mkdir -p "$CFG_DIR"
printf 'variable "gitlab_runner" {}\n' > "${CFG_DIR}/variables.tf"
printf 'gitlab_runner = {}\n' > "${CFG_DIR}/terraform.tfvars"
echo 'backend "http" {}' > "${CFG_DIR}/backend.tf"

TFSTUB="${WORK}/tfstub"; mkdir -p "$TFSTUB"
cat > "${TFSTUB}/terraform" <<'EOF'
#!/bin/bash
# terraform console の偽物。-chdir で渡されたディレクトリの中身を記録する。
for a in "$@"; do [[ "$a" == -chdir=* ]] && ls "${a#-chdir=}" | tr '\n' ' ' > "${TF_STUB_LS}"; done
cat >/dev/null
[[ -n "${TF_STUB_ERR:-}" ]] && printf '%s\n' "$TF_STUB_ERR" >&2
[[ -n "${TF_STUB_OUT:-}" ]] && printf '%b' "$TF_STUB_OUT"
exit "${TF_STUB_RC:-0}"
EOF
chmod +x "${TFSTUB}/terraform"
CONFIG_JSON='{"extra_runners":[{"gitlab_project_id":11111111,"token_store":"s-b"},{"gitlab_project_id":2,"token_store":"s-c"}],"runner_token_ssm_parameter_name":"/p/token"}'
# 実物と同じ形: jsonencode の結果は HCL の文字列として 1 行で出る。
HCL_LINE="$(python3 -c 'import json,sys; print(json.dumps(sys.argv[1]))' "$CONFIG_JSON")"
tf_run() { run_glr PATH="${TFSTUB}:${PATH_WITH_STUBS}" TF_STUB_LS="${WORK}/tf.ls" "$@"; }

capture tf_run TF_STUB_OUT="${HCL_LINE}\n" -- glr_read_config "$CFG_DIR"
expect_eq "terraform console の出力（HCL の文字列の JSON）を 2 回解いて object にする" "0" "$RC"
out_has "extra_runners が読める" '"token_store": "s-b"'
expect_eq "環境ルートで console を叩かず、variables.tf と terraform.tfvars だけを写した一時ディレクトリで叩く" \
  "terraform.tfvars variables.tf " "$(cat "${WORK}/tf.ls")"

check "terraform が終了コード 0 でなければ止まる" 2 "終了コード 1" \
  tf_run TF_STUB_RC=1 TF_STUB_ERR="Error: boom" -- glr_read_config "$CFG_DIR"
# validation の違反は、エラーを標準エラーに出したまま終了コード 0 で値を返す（1.14.8 で実測）。
check "終了コード 0 でも標準エラーに何か出ていれば止まる（validation の違反）" 2 "標準エラーに出力" \
  tf_run TF_STUB_OUT="${HCL_LINE}\n" TF_STUB_ERR="Error: Invalid value for variable" -- glr_read_config "$CFG_DIR"
# 警告は標準出力に値より前に出る（終了コード 0・標準エラーは空）。
check "標準出力が 1 行でなければ止まる（警告が値より前に混ざる）" 2 "1 行ではありません" \
  tf_run TF_STUB_OUT="Warning: Value for undeclared variable\n${HCL_LINE}\n" -- glr_read_config "$CFG_DIR"
check "出力が JSON として解けなければ止まる" 2 "JSON として解けません" \
  tf_run TF_STUB_OUT='"not json"\n' -- glr_read_config "$CFG_DIR"
check "出力が空なら止まる（0 件として続けない）" 2 "1 行ではありません" \
  tf_run -- glr_read_config "$CFG_DIR"
mkdir -p "${WORK}/only-variables"; printf 'variable "gitlab_runner" {}\n' > "${WORK}/only-variables/variables.tf"
check "terraform.tfvars が無ければ止まる" 2 "terraform.tfvars を読めません" \
  tf_run -- glr_read_config "${WORK}/only-variables"
check "variables.tf が無ければ止まる" 2 "variables.tf を読めません" \
  tf_run -- glr_read_config "${WORK}/nowhere"

# ================================================================
echo
echo "=== 6. 対象 Runner の一覧（primary + extra_runners）==="

expect_eq "primary が先頭で、extra_runners の並びが保たれる" \
"s-primary	1	gcp-test	self-hosted,gcp/test
s-b	11111111	gcp-test	self-hosted,gcp/test
s-c	2	gcp-test	self-hosted,gcp/test" \
  "$(run_glr -- glr_targets tsv "$CONFIG_JSON" 1 gcp-test "$TAGS" --primary-store s-primary 2>&1)"
expect_eq "primary の置き場を config のキーから読める（AWS は tfvars が持つ）" \
"/p/token	1	aws-test	self-hosted,test" \
  "$(run_glr -- glr_targets tsv '{"extra_runners":[],"runner_token_ssm_parameter_name":"/p/token"}' 1 aws-test self-hosted,test --primary-store-key runner_token_ssm_parameter_name 2>&1)"
check "extra_runners が 0 件でも primary の 1 本は出る" 0 "^s-primary	1	" \
  run_glr -- glr_targets tsv '{"extra_runners":[]}' 1 gcp-test "$TAGS" --primary-store s-primary
check "primary のプロジェクトが extra_runners と重複したら止まる" 2 "project_id が重複" \
  run_glr -- glr_targets tsv "$CONFIG_JSON" 2 gcp-test "$TAGS" --primary-store s-primary
check "primary の置き場が extra_runners と重複したら止まる" 2 "store が重複" \
  run_glr -- glr_targets tsv "$CONFIG_JSON" 1 gcp-test "$TAGS" --primary-store s-b
check "extra_runners が無い（旧形式の tfvars）なら止まる" 2 "extra_runners（list）がありません" \
  run_glr -- glr_targets tsv '{"extra_ssm_parameter_names":["/a"]}' 1 gcp-test "$TAGS" --primary-store s-primary

# ================================================================
echo
echo "=== 結果 ==="
dups="$(printf '%s' "$check_names" | sort | uniq -d)"
total=$((pass + fail))
echo "${pass} passed, ${fail} failed（${total} 件）"
if [[ -n "$dups" ]]; then
  echo "ERROR: check の名前が重複しています（FAIL 行からどちらか分からなくなる）:"; indent "$dups"; exit 1
fi
if (( total != EXPECTED_CHECKS )); then
  echo "ERROR: 実行した check が ${total} 件で、想定の ${EXPECTED_CHECKS} 件と違います（check がまるごと消えた可能性）"; exit 1
fi
(( fail == 0 ))
