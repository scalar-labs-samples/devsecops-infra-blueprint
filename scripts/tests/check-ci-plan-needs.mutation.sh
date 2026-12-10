#!/usr/bin/env sh
# scripts/check-ci-plan-needs.sh のガードをわざと1つずつ壊し、
# 検査が「意図したガードで」ERROR になるかを確かめる（負のテスト）。
#
# 使い方: sh scripts/tests/check-ci-plan-needs.mutation.sh
#
# 検査は「通るように書く」ことができてしまうため、正常系（実際の .gitlab-ci.yml）が
# 通ることだけでは何かを見ている保証にならない。壊したのに通った箇所（MISS）は、
# その検査が何も見ていないということ。
#
# 落ちた理由まで見るのは、別のガードが先に落ちているだけだと当のガードが未証明の
# まま緑になるため。各変異は期待するガード（下の理由コード）を宣言し、
# 違うガードで落ちた場合は WRONG として失敗させる。
#
# 実ファイルは書き換えない。.gitlab-ci.yml を一時ファイルに複製し、
# 複製側を壊して scripts/check-ci-plan-needs.sh に引数で渡す。
set -u

HERE=$(cd "$(dirname "$0")" && pwd)
REPO_ROOT=$(cd "${HERE}/../.." && pwd)
SUT="${REPO_ROOT}/scripts/check-ci-plan-needs.sh"
SRC="${REPO_ROOT}/.gitlab-ci.yml"

# 変異の総数を固定する。壊し方が陳腐化して適用されなくなっても
# 「検知 0 / 見逃し 0」で緑になることを防ぐ。
EXPECTED_MUTATIONS=68

# 理由コード → 検知メッセージの照合パターン。
# NOFILE と ZERO はどちらも「見つかりません」を含むため、行末で区別する
# （ZERO 側は「…見つかりませんでした。」で終わる）。
reason_pattern() {
  case "$1" in
    NEEDS)   echo 'needs: が無いものがあります' ;;
    ZERO)    echo '1本も見つかりませんでした' ;;
    HIDDEN)  echo 'hidden job テンプレートが stage:' ;;
    INCLUDE) echo 'include: の内容が既知のものと違います' ;;
    NOFILE)  echo 'が見つかりません$' ;;
    UNPARSED) echo 'ジョブ名として解析できない' ;;
    MERGE)   echo 'merge key \(<<:\) がマッピングのキー' ;;
    REFSTAGE) echo 'stage: の値が素のステージ名ではない' ;;
    NOENV)   echo 'environment: が無いものがあります' ;;
    APPLYZERO) echo 'stage が apply のジョブが1本も見つかりませんでした' ;;
    BADACTION) echo 'action: が start 以外のものがあります' ;;
    NOGUARD) echo 'script: の最初の要素が main 先頭の確認ではない' ;;
    GUARDBODY) echo '\.apply_guard\.main_head_check の中身が想定と違います' ;;
    EXTRAMISSING) echo 'main 先頭の確認を付けたはずのジョブ .* が見つかりません' ;;
    GCPENV)  echo 'で取り込むジョブで environment: が無いものがあります' ;;
    GCPEXEMPT) echo '免除に名指ししたジョブが .*見つかりません' ;;
    GCPEXEMPTBS) echo '免除に名指ししたジョブが自分のブロックに before_script: \[\] を持っていません' ;;
    GCPACTION) echo 'action: が prepare / access 以外のものがあります' ;;
    GCPGUARD) echo 'の before_script に WIF 変数の空チェックが見つかりません' ;;
    GCPZERO) echo 'を extends で継ぐか !reference で取り込むジョブが1本も見つかりませんでした' ;;
    GCPANCHOR) echo 'に届くテンプレート・ジョブで YAML アンカー' ;;
    GCPNOBS) echo 'の before_script を取り込んでいないものがあります' ;;
    *)       echo "" ;;
  esac
}

for p in "${SUT}" "${SRC}"; do
  if [ ! -e "${p}" ]; then
    echo "ERROR: ${p} がありません（リポジトリルートから実行してください）" >&2
    exit 1
  fi
done

WORK=$(mktemp -d)
trap 'rm -rf "${WORK}"' EXIT
trap 'rm -rf "${WORK}"; exit 1' HUP INT TERM

PRISTINE="${WORK}/pristine.yml"
cp "${SRC}" "${PRISTINE}"

# sed -i は GNU と BSD で書式が違うため使わない
edit() { f="$1"; shift; sed "$@" "${f}" > "${f}.new" && mv "${f}.new" "${f}"; }

caught=0
missed=0
T=""

# 変異前に呼ぶ。壊す対象を pristine から作り直す
reset_file() {
  cp "${PRISTINE}" "${WORK}/mutant.yml"
  T="${WORK}/mutant.yml"
}

# 陽性対照: 壊していない実ファイルは通らなければならない。
# ここが落ちるならハーネス側か検査本体が壊れており、以降の判定は信用できない。
reset_file
if ! baseline=$(sh "${SUT}" "${T}" 2>&1); then
  echo "ERROR: 壊していない .gitlab-ci.yml で検査が落ちました（ハーネスまたは検査が壊れています）" >&2
  echo "${baseline}" >&2
  exit 1
fi
echo "=== 陽性対照: 壊していない .gitlab-ci.yml は通過 ==="
echo "${baseline}"
echo

# try <名前> <期待する理由コード> <変異を行うシェル関数名>
try() {
  name="$1"; want="$2"; mutate="$3"
  pattern=$(reason_pattern "${want}")
  if [ -z "${pattern}" ]; then
    printf 'BUG  %-44s ← 理由コード %s が未定義\n' "${name}" "${want}"
    missed=$((missed + 1))
    return
  fi
  reset_file
  "${mutate}"
  # ファイル削除の変異は diff が成立しない。消えたこと自体が適用結果なので個別に扱う。
  if [ ! -e "${T}" ]; then
    :
  elif diff "${PRISTINE}" "${T}" >/dev/null 2>&1; then
    printf 'BUG  %-44s ← 変異がファイルに適用されていない\n' "${name}"
    missed=$((missed + 1))
    return
  fi
  if out=$(sh "${SUT}" "${T}" 2>&1); then
    printf 'MISS %-44s ← 壊したのに検査が通った\n' "${name}"
    echo "${out}" | sed 's/^/       /'
    missed=$((missed + 1))
    return
  fi
  # 一時ディレクトリの絶対パスはメッセージを押し出して読めなくするため畳んでから照合する
  msg=$(echo "${out}" | sed "s|${WORK}/||g")
  if ! echo "${msg}" | grep -qE "${pattern}"; then
    printf 'WRONG %-43s ← 落ちたが別のガード（期待: %s）\n' "${name}" "${want}"
    echo "${msg}" | sed 's/^/       /'
    missed=$((missed + 1))
    return
  fi
  printf 'OK   %-44s %-7s %s\n' "${name}" "${want}" \
    "$(echo "${msg}" | grep -E 'ERROR' | head -1 | cut -c1-60)"
  caught=$((caught + 1))
}

# --- needs: の付け忘れを見ているか --------------------------------------
# NOTE: BSD sed は `{cmd}` の cmd を `;` で終端しないと
# "extra characters at the end of d command" で構文エラーになる（GNU sed は許容する）。

# 01: 単発ジョブ（extends なし）の needs: [] を削る
m01() { edit "${T}" '/^terraform_fmt:$/,/^[A-Za-z_]/{/^  needs: \[\]$/d;}'; }

# 02: extends 経由のジョブから needs: ["..."] を削る（チェーン側の needs も見ているか）
m02() { edit "${T}" '/^terraform_gcp_k8s_plan:$/,/^[A-Za-z_]/{/^  needs: \["terraform_gcp_k8s_validate"\]$/d;}'; }

# 03: 実際の回帰シナリオ。plan ステージに needs: の無い新規ジョブを追加する
m03() {
  cat >> "${T}" <<'JOB'

new_plan_job_without_needs:
  stage: plan
  script:
    - echo "needs: を書き忘れた新規ジョブ"
JOB
}

# --- stage の書式が変わっても列挙できるか --------------------------------
# 以下3本は「needs 無しのジョブを、今と違う書式の stage: で追加する」。
# 書式の正規化が効いていなければジョブが列挙から漏れ、検査は緑になる（＝MISS で露見する）。

# 04: stage の値がクォートされている
m04() {
  cat >> "${T}" <<'JOB'

quoted_stage_job_without_needs:
  stage: "plan"
  script:
    - echo "stage がクォートされている"
JOB
}

# 05: stage に行末コメントが付いている
m05() {
  cat >> "${T}" <<'JOB'

commented_stage_job_without_needs:
  stage: plan # 入口ジョブ
  script:
    - echo "stage に行末コメント"
JOB
}

# 06: ジョブ配下のインデントが2スペースでない
m06() {
  cat >> "${T}" <<'JOB'

deep_indent_job_without_needs:
    stage: plan
    script:
      - echo "4スペースインデント"
JOB
}

# --- 列挙が空になる経路を合格にしていないか ------------------------------

# 07: plan ステージ自体が消える（stage: plan を全部 stage: apply に変える）
m07() { edit "${T}" 's/^  stage: plan$/  stage: apply/'; }

# 08: ファイルが空になる（合格にならないこと。空ファイルでは include: が先に当たる）
m08() { : > "${T}"; }


# 09: 対象ファイルが存在しない
m09() { rm -f "${T}"; }

# --- stage が静的解析から見えなくなる経路を塞げているか --------------------

# 10: hidden job テンプレートが stage: を隠し持つ（extends 元に stage がある抜け道）
m10() {
  cat >> "${T}" <<'HIDDEN'

.new_hidden_with_stage:
  stage: plan
HIDDEN
}

# 11: include: が増える（テンプレート由来のジョブは静的解析から見えない）
m11() { edit "${T}" 's|^  - template: Security/SAST.gitlab-ci.yml$|  - template: Security/SAST.gitlab-ci.yml\
  - template: Jobs/Build.gitlab-ci.yml|'; }

# 12: include: が減る（既知の前提が崩れたこと自体を検出できるか）
m12() { edit "${T}" '/^  - template: Security\/SAST.gitlab-ci.yml$/d'; }

# 13: include: と stages: は無傷のまま、ジョブだけが1本も無くなる。
#     08 は include ガードで先に止まるため、列挙が0件になる経路はこちらで確かめる。
# sed の `,$d`（末尾まで削除）は shellcheck が $d を変数展開と読んで SC2016 を出すため awk で書く
m13() { awk '/^default:$/ { exit } { print }' "${T}" > "${T}.new" && mv "${T}.new" "${T}"; }

# --- 列0のキーが解析できず、直前のジョブに stage:/needs: が足し込まれる経路 ---
# 14〜20 はいずれも「アキュムレータのリセットが起きない」ことに由来する同じクラス。
# リセット契機が「ジョブ名の形に合う行」だけだと、形に合わないキーの配下にある
# stage: / needs: が直前のジョブに帰属し、needs: 無しの plan ジョブが黙って合格する。
# 14 と 16 は needs: 欠落として、15/17/18/19 は解析不能キーとして落ちなければならない。

# 14: needs: 無しの plan ジョブの直後に、needs: を持つ hidden テンプレートを置く。
#     .foo: でリセットされないと、テンプレートの needs: が直前のジョブに帰属する。
#     これは .terraform_base 等へ needs: [] をくくり出す DRY 化として自然に起きる。
m14() {
  cat >> "${T}" <<'JOB'

leaky_plan_job_without_needs:
  stage: plan
  script:
    - echo "needs: を持たない"

.leaky_template_with_needs:
  needs: []
JOB
}

# 15: ジョブ名がクォートされている（YAML としては正当）
m15() {
  cat >> "${T}" <<'JOB'

"quoted plan job":
  stage: plan
  script:
    - echo "クォート付きのジョブ名"
JOB
}

# 16: ジョブ名の行に行末コメントが付く（このファイルは stages: や image: で日常的に使う書式）
m16() {
  cat >> "${T}" <<'JOB'

commented_key_job_without_needs: # 入口ジョブ
  stage: plan
  script:
    - echo "ジョブ名の行に行末コメント"
JOB
}

# 17: ジョブ名が数字始まり
m17() {
  cat >> "${T}" <<'JOB'

2nd_plan_job_without_needs:
  stage: plan
  script:
    - echo "数字始まりのジョブ名"
JOB
}

# 18: ジョブ名がハイフン始まり
m18() {
  cat >> "${T}" <<'JOB'

-hyphen-plan-job-without-needs:
  stage: plan
  script:
    - echo "ハイフン始まりのジョブ名"
JOB
}

# 19: ジョブ名に空白を含む（クォート無し）
m19() {
  cat >> "${T}" <<'JOB'

plan job with spaces:
  stage: plan
  script:
    - echo "空白を含むジョブ名"
JOB
}

# --- extends / include 以外で属性が持ち込まれる経路 ------------------------

# 20: YAML の merge key で stage: を持ち込む。参照先を実ジョブにしてあるため
#     hidden テンプレートの stage: ガードには当たらない（別経路であることの確認）。
m20() {
  cat >> "${T}" <<'JOB'

anchored_plan_job: &plan_anchor
  stage: plan
  needs: []
  script:
    - echo "anchor 元"

merged_plan_job_without_needs:
  <<: *plan_anchor
  script:
    - echo "merge 先。自分のブロックに stage: が無い"
JOB
}

# 21: stage: の値を !reference にする。GitLab 独自タグで他所の値を持ち込む機構。
#     値が解決できないため「plan ではない」と判定されると、そのジョブは列挙から消える。
m21() {
  cat >> "${T}" <<'JOB'

.stage_holder:
  needs: []

referenced_stage_job_without_needs:
  stage: !reference [.stage_holder, stage]
  script:
    - echo "stage の値が !reference"
JOB
}

# 22: stage: の値を YAML alias にする（!reference と同じく値が他所にある）
m22() {
  cat >> "${T}" <<'JOB'

.alias_stage_holder:
  variables:
    PLAN_STAGE: &plan_stage_alias plan

aliased_stage_job_without_needs:
  stage: *plan_stage_alias
  script:
    - echo "stage の値が alias"
JOB
}

# 23: ジョブ直下より深いところに needs: を置く。深さを見ずにテキストで拾っていると
#     これを直下の needs: と同一視し、needs: を持たない plan ジョブが黙って合格する。
m23() {
  cat >> "${T}" <<'JOB'

deep_needs_job_without_needs:
  stage: plan
  trigger:
    needs: dummy
  script:
    - echo "job 直下ではない needs:"
JOB
}

# --- apply ジョブの environment: を見ているか-------------------------

# 24: 既存の apply ジョブから environment: を削る
m24() { edit "${T}" '/^terraform_gcp_k8s_apply:$/,/^[A-Za-z_]/{/^  environment:$/d;/^    name: gcp-.*-k8s$/d;}'; }

# 25: environment: の無い apply ジョブを追加する
m25() {
  cat >> "${T}" <<'JOB'

new_apply_job_without_environment:
  stage: apply
  script:
    - echo "environment: を書き忘れた新規ジョブ"
JOB
}

# 26: environment: をジョブ直下より深い位置に置く（直下のものと同一視しないか）
m26() {
  cat >> "${T}" <<'JOB'

deep_env_apply_job:
  stage: apply
  variables:
    environment: dummy
  script:
    - echo "job 直下ではない environment:"
JOB
}

# 27: environment: をコメントアウトする
m27() { edit "${T}" '/^terraform_gcp_k8s_apply:$/,/^[A-Za-z_]/{s/^  environment:$/  # environment:/;s/^    name: gcp-/  #   name: gcp-/;}'; }

# 28: stage: apply を全部別のステージにする（0件を合格にしないか）
m28() { edit "${T}" 's/^  stage: apply$/  stage: deploy/'; }

# 29: environment: の配下に action: prepare を足す（deployment が作られず outdated 判定が効かない）
m29() { edit "${T}" '/^terraform_gcp_k8s_apply:$/,/^[A-Za-z_]/{s/^    name: gcp-\(.*\)-k8s$/    name: gcp-\1-k8s\
    action: prepare/;}'; }

# 30: フロー形式の environment: で action: verify を付けた apply ジョブを追加する
m30() {
  cat >> "${T}" <<'JOB'

flow_env_apply_job:
  stage: apply
  environment: { name: "aws-staging-flow", action: verify }
  script:
    - !reference [.apply_guard, main_head_check]
    - echo "フロー形式の action"
JOB
}

# 31: 既存の apply ジョブから main 先頭の確認を削る
m31() { edit "${T}" '/^terraform_gcp_infra_apply:$/,/^[A-Za-z_]/{/^    - !reference \[\.apply_guard, main_head_check\]$/d;}'; }

# 32: main 先頭の確認をコメントアウトする
m32() { edit "${T}" '/^terraform_gcp_k8s_apply:$/,/^[A-Za-z_]/{s/^    - !reference \[\.apply_guard, main_head_check\]$/    # - !reference [.apply_guard, main_head_check]/;}'; }

# 33: main 先頭の確認を terraform apply の後ろに回す（apply の前に走らない）
m33() {
  cat >> "${T}" <<'JOB'

guard_after_apply_job:
  stage: apply
  environment:
    name: aws-staging-guard-after
  script:
    - terraform apply -auto-approve
    - !reference [.apply_guard, main_head_check]
JOB
}

# 34: main 先頭の確認を after_script にだけ置く
m34() {
  cat >> "${T}" <<'JOB'

guard_in_after_script_job:
  stage: apply
  environment:
    name: aws-staging-guard-after-script
  script:
    - terraform apply -auto-approve
  after_script:
    - !reference [.apply_guard, main_head_check]
JOB
}

# 35: main 先頭の確認をジョブ直下より深い位置（variables の中の script:）に置く
m35() {
  cat >> "${T}" <<'JOB'

deep_guard_apply_job:
  stage: apply
  environment:
    name: aws-staging-deep-guard
  variables:
    script:
      - !reference [.apply_guard, main_head_check]
  script:
    - terraform apply -auto-approve
JOB
}

# 36: .apply_guard の中身を何もしないコマンドに差し替える（参照しているジョブは全部通ってしまう）
m36() { edit "${T}" 's|^    - sh scripts/ci/check-main-head.sh$|    - "true"|'; }

# 37: .apply_guard の中身の前に1行足す（先に exit 0 すれば判定が走らない）
m37() { edit "${T}" 's|^    - sh scripts/ci/check-main-head.sh$|    - exit 0\
    - sh scripts/ci/check-main-head.sh|'; }

# --- GCP の WIF 変数を読むジョブの environment: を見ているか ----------
# 各ジョブは environment: の3行（environment: / name: / action:）を範囲で消す。
# 4本の変数は environment_scope で分けてあり、environment: の無いジョブには値が届かない。

# 40: plan（.gcp_terraform_infra_base 経由）から environment: を削る
m40() { edit "${T}" '/^terraform_gcp_infra_plan:$/,/^[A-Za-z_]/{/^  environment:$/,/^    action: prepare$/d;}'; }

# 41: refresh plan（.gcp_terraform_k8s_vault_base 経由。base が2段）から environment: を削る
m41() { edit "${T}" '/^terraform_gcp_k8s_plan_refresh:$/,/^[A-Za-z_]/{/^  environment:$/,/^    action: prepare$/d;}'; }

# 42: 夜間停止（.gcp_kubectl_base 経由）から environment: を削る。止め損ねて一晩課金が続く経路
m42() { edit "${T}" '/^env:stop:gcp:$/,/^[A-Za-z_]/{/^  environment:$/,/^    action: access$/d;}'; }

# 43: schema:load:gcp から environment: を削る（stage が plan でも apply でもないジョブ）
m43() { edit "${T}" '/^schema:load:gcp:$/,/^[A-Za-z_]/{/^  environment:$/,/^    action: access$/d;}'; }

# 44: validate 以外のジョブに before_script: [] を足しても免除にならない（environment: も消す）
m44() {
  edit "${T}" '/^terraform_gcp_k8s_plan:$/,/^[A-Za-z_]/{/^  environment:$/,/^    action: prepare$/d;}'
  edit "${T}" '/^terraform_gcp_k8s_plan:$/,/^[A-Za-z_]/{s|^  stage: plan$|  stage: plan\
  before_script: []|;}'
}

# 45: 免除に名指ししたジョブを改名する（免除が黙って別のジョブに残らないか）
m45() { edit "${T}" 's/^terraform_gcp_infra_validate:$/terraform_gcp_infra_check:/'; }

# 46: .gcp_terraform_base を参照ごと改名する（検査が辿る先を失った状態を合格にしないか。
#     定義の行だけ変えても extends: の名前は残るので、全部の出現を変える）
m46() { edit "${T}" 's/\.gcp_terraform_base/.gcp_terraform_core/g'; }

# 47: フロー形式の extends（extends: [.a]）で WIF のテンプレートを継ぐ environment 無しのジョブを足す
m47() {
  cat >> "${T}" <<'JOB'

gcp_flow_extends_job:
  extends: [.gcp_kubectl_base]
  stage: ops
  needs: []
  script:
    - echo flow
JOB
}

# 48: ブロック形式の extends（- .a の列）で WIF のテンプレートを継ぐ environment 無しのジョブを足す
m48() {
  cat >> "${T}" <<'JOB'

gcp_block_extends_job:
  extends:
    - .gcp_terraform_k8s_base
  stage: ops
  needs: []
  script:
    - echo block
JOB
}

# 49: キーと同じ字下げのブロック形式 extends（YAML として正しい）で environment 無しのジョブを足す
m49() {
  cat >> "${T}" <<'JOB'

gcp_block_same_indent_job:
  extends:
  - .gcp_kubectl_base
  stage: ops
  needs: []
  script:
    - echo same-indent
JOB
}

# 50: plan の action: prepare を消す（省略は start と同じで deployment を作り、outdated 判定に混ざる）
m50() { edit "${T}" '/^terraform_gcp_infra_plan:$/,/^[A-Za-z_]/{/^    action: prepare$/d;}'; }

# 51: kubectl 系の action: access を start に変える
m51() { edit "${T}" '/^env:start:gcp:$/,/^[A-Za-z_]/{s/^    action: access$/    action: start/;}'; }

# 52: .gcp_terraform_base の空チェックを削る（name: の取り違えの受け皿が黙って消えないか）
# shellcheck disable=SC2016 # sed の式に .gitlab-ci.yml の ${...} を字面で書く
m52() { edit "${T}" '/^      if \[ -z "\${GOOGLE_WORKLOAD_IDENTITY_PROVIDER:-}" \]/d'; }

# 53: 空チェックの条件を弱める（片方の変数だけを見る）
# shellcheck disable=SC2016 # 同上
m53() { edit "${T}" 's/^      if \[ -z "\${GOOGLE_WORKLOAD_IDENTITY_PROVIDER:-}" \] || \[ -z "\${GCP_SERVICE_ACCOUNT:-}" \]; then$/      if [ -z "${GCP_SERVICE_ACCOUNT:-}" ]; then/'; }

# 54: 空チェックの本体の exit 1 を true に変える（条件の行は残るが、空でも落ちない）
m54() { edit "${T}" '/GCP_SERVICE_ACCOUNT が空です（environment/,/^      fi$/{s/^        exit 1$/        true/;}'; }

# 55: 空チェックの本体の先頭に exit 0 を挟む
m55() { edit "${T}" '/GCP_SERVICE_ACCOUNT が空です/{s/^\(        \)echo/\1exit 0\
\1echo/;}'; }

# 56: 空チェックの echo の行末に ; exit 0 を足す（行頭は echo のままでも本体が無効になる）
m56() { edit "${T}" '/GCP_SERVICE_ACCOUNT が空です（environment/s/ >&2$/ >\&2; exit 0/'; }

# 57: 免除した validate から before_script: [] を消す（免除の根拠が消えても免除が残らないか）
m57() { edit "${T}" '/^terraform_gcp_k8s_validate:$/,/^[A-Za-z_]/{/^  before_script: \[\]$/d;}'; }

# 58: 免除の名前に . を含む別名のジョブを足す（名前を正規表現で照合すると . が _ に一致して免除される）
m58() {
  cat >> "${T}" <<'JOB'

terraform_gcp.infra_validate:
  extends: .gcp_kubectl_base
  stage: ops
  needs: []
  before_script: []
  script:
    - echo regex
JOB
}

# 59: 空チェックを .gcp_terraform_base の after_script に移す（各ジョブは before_script だけを取り込むので全ジョブで消える）
m59() {
  awk '
    /^    # 4本は environment_scope（gcp-<環境>-\*）で分けるので/ { print "  after_script:" }
    { print }
  ' "${PRISTINE}" > "${T}"
}

# 60: .gcp_kubectl_base の before_script から .gcp_terraform_base の取り込みを外す（kubectl 系 3 本で認証と空チェックが消える）
m60() { edit "${T}" '/^\.gcp_kubectl_base:$/,/^[A-Za-z_.]/{/^    - !reference \[\.gcp_terraform_base, before_script\]$/d;}'; }

# 61: .gcp_kubectl_base を継ぎ、自分の before_script を取り込みなしで書き直したジョブを足す
m61() {
  cat >> "${T}" <<'JOB'

gcp_own_before_script_job:
  extends: .gcp_kubectl_base
  stage: ops
  needs: []
  environment:
    name: gcp-${GCP_ENVIRONMENT}-ops
    action: access
  before_script:
    - echo no-auth
  script:
    - echo own-before-script
JOB
}

# 62: 取り込みのキーを before_script から after_script に取り違える（!reference の名前だけで判定していないか）
m62() { edit "${T}" '/^\.gcp_kubectl_base:$/,/^[A-Za-z_.]/{s/^    - !reference \[\.gcp_terraform_base, before_script\]$/    - !reference [.gcp_terraform_base, after_script]/;}'; }

# 63: extends で継がず、before_script の !reference だけで 4本を読むジョブを environment 無しで足す
m63() {
  cat >> "${T}" <<'JOB'

gcp_reference_only_job:
  stage: ops
  needs: []
  before_script:
    - !reference [.gcp_terraform_base, before_script]
  script:
    - echo reference-only
JOB
}

# 64: 63 と同じジョブを、before_script と同じ行のフロー形式で書く（キーの行の !reference も拾うか）
m64() {
  cat >> "${T}" <<'JOB'

gcp_reference_flow_job:
  stage: ops
  needs: []
  before_script: [!reference [.gcp_terraform_base, before_script]]
  script:
    - echo reference-flow
JOB
}

# 65: before_script ではなく script: の中で .gcp_terraform_base を !reference するジョブを environment 無しで足す
m65() {
  cat >> "${T}" <<'JOB'

gcp_reference_in_script_job:
  stage: ops
  needs: []
  script:
    - !reference [.gcp_terraform_base, before_script]
    - echo reference-in-script
JOB
}

# 66〜70: 4本を読むのに、名前の字面の照合では数えられない形（!reference の書き方を列挙すると、列挙しなかった形が素通りする）
# 66: !reference の列をブロック形式で改行して書く
m66() {
  cat >> "${T}" <<'JOB'

gcp_reference_block_job:
  stage: ops
  needs: []
  script:
    - !reference
      - .gcp_terraform_base
      - before_script
JOB
}

# 67: テンプレート名を引用符で囲む
m67() {
  cat >> "${T}" <<'JOB'

gcp_reference_quoted_job:
  stage: ops
  needs: []
  before_script: [!reference [".gcp_terraform_base", before_script]]
  script:
    - echo quoted
JOB
}

# 68: 中継の hidden テンプレートが !reference で取り込み、ジョブはそれを extends する
m68() {
  cat >> "${T}" <<'JOB'

.gcp_reference_mid:
  before_script:
    - !reference [.gcp_terraform_base, before_script]

gcp_reference_mid_job:
  extends: .gcp_reference_mid
  stage: ops
  needs: []
  script:
    - echo mid
JOB
}

# 69: base に届くテンプレートで YAML アンカーを定義し、ジョブが *alias で取り込む
m69() {
  cat >> "${T}" <<'JOB'

.gcp_reference_anchor:
  extends: .gcp_terraform_base
  shared: &gcp_anchor_steps
    - echo anchored

gcp_reference_alias_job:
  stage: ops
  needs: []
  before_script: *gcp_anchor_steps
  script:
    - echo alias
JOB
}

# 70: base を継ぐ中継テンプレート（.gcp_kubectl_base）を script: の中で !reference する
m70() {
  cat >> "${T}" <<'JOB'

gcp_reference_kubectl_job:
  stage: ops
  needs: []
  script:
    - !reference [.gcp_kubectl_base, before_script]
JOB
}

echo "=== わざと壊して、意図したガードで落ちるかを見る ==="
echo

try "01 単発ジョブの needs: [] を削除"          NEEDS   m01
try "02 extends ジョブの needs: を削除"         NEEDS   m02
try "03 needs無しの新規ジョブを plan に追加"    NEEDS   m03
try "04 stage: \"plan\" (クォート) で追加"      NEEDS   m04
try "05 stage: plan # コメント付きで追加"       NEEDS   m05
try "06 4スペースインデントで追加"              NEEDS   m06
try "07 stage: plan を全部 apply に変更"        ZERO    m07
try "08 ファイルを空にする"                     INCLUDE m08
try "09 対象ファイルが存在しない"               NOFILE  m09
try "10 hidden template に stage: を持たせる"   HIDDEN  m10
try "11 include: を1本増やす"                   INCLUDE m11
try "12 include: を1本減らす"                   INCLUDE m12
try "13 ジョブを全部消す(include は残す)"       ZERO     m13
try "14 needs無しジョブの直後に hidden template" NEEDS    m14
try "15 クォート付きのジョブ名で追加"           UNPARSED m15
try "16 ジョブ名の行末コメント付きで追加"       NEEDS    m16
try "17 数字始まりのジョブ名で追加"             UNPARSED m17
try "18 ハイフン始まりのジョブ名で追加"         UNPARSED m18
try "19 空白を含むジョブ名で追加"               UNPARSED m19
try "20 merge key (<<:) で stage を持ち込む"    MERGE    m20
try "21 stage: の値を !reference にする"        REFSTAGE m21
try "22 stage: の値を alias (*anchor) にする"   REFSTAGE m22
try "23 job 直下より深い位置に needs: を置く"   NEEDS    m23
try "24 apply ジョブの environment: を削除"     NOENV    m24
try "25 environment無しの apply ジョブを追加"   NOENV    m25
try "26 job 直下より深い位置に environment:"    NOENV    m26
try "27 environment: をコメントアウト"          NOENV    m27
try "28 stage: apply を全部別ステージに変更"    APPLYZERO m28
try "29 environment: に action: prepare を足す"  BADACTION m29
try "30 フロー形式で action: verify の apply"   BADACTION m30
try "31 apply ジョブの main 先頭確認を削除"     NOGUARD  m31
try "32 main 先頭確認をコメントアウト"          NOGUARD  m32
try "33 main 先頭確認を apply の後ろに置く"     NOGUARD  m33
try "34 main 先頭確認を after_script にだけ置く" NOGUARD m34
try "35 job 直下より深い位置に main 先頭確認"   NOGUARD  m35
try "36 .apply_guard の中身を true に差し替え"   GUARDBODY m36
try "37 .apply_guard の中身の前に exit 0"       GUARDBODY m37
try "40 plan（infra）の environment: を削除"      GCPENV   m40
try "41 refresh plan の environment: を削除"     GCPENV   m41
try "42 env:stop:gcp の environment: を削除"     GCPENV   m42
try "43 schema:load:gcp の environment: を削除"  GCPENV   m43
try "44 before_script: [] を足しても免除でない"  GCPENV   m44
try "45 免除に名指ししたジョブを改名"            GCPEXEMPT m45
try "46 .gcp_terraform_base を改名"              GCPZERO  m46
try "47 フロー形式 extends の environment 無し"  GCPENV   m47
try "48 ブロック形式 extends の environment 無し" GCPENV   m48
try "49 同じ字下げのブロック形式 extends"        GCPENV   m49
try "50 plan の action: prepare を削除"          GCPACTION m50
try "51 kubectl 系の action を start に変更"     GCPACTION m51
try "52 WIF 変数の空チェックを削除"              GCPGUARD m52
try "53 空チェックを片方の変数だけに弱める"      GCPGUARD m53
try "54 空チェックの exit 1 を true に変更"      GCPGUARD m54
try "55 空チェックの本体に exit 0 を挟む"        GCPGUARD m55
try "56 空チェックの echo の行末に ; exit 0"     GCPGUARD m56
try "57 免除した validate の before_script: [] を削除" GCPEXEMPTBS m57
try "58 免除の名前の . を正規表現で照合しない"   GCPENV   m58
try "59 空チェックを after_script に移す"        GCPGUARD m59
try "60 kubectl 系テンプレートの取り込みを外す"  GCPNOBS  m60
try "61 before_script を取り込みなしで書き直す"  GCPNOBS  m61
try "62 取り込みのキーを after_script に変える"  GCPNOBS  m62
try "63 extends せず !reference だけで取り込む"   GCPENV   m63
try "64 同じ行のフロー形式で !reference する"    GCPENV   m64
try "65 script: の中で !reference する"          GCPENV   m65
try "66 !reference の列を改行して書く"           GCPENV   m66
try "67 テンプレート名を引用符で囲む"            GCPENV   m67
try "68 中継テンプレート経由で取り込む"          GCPENV   m68
try "69 base に届くテンプレートでアンカー定義"   GCPANCHOR m69
try "70 base を継ぐテンプレートを !reference"    GCPENV   m70

echo
printf '=== 検知 %d 件 / 見逃し・誤検知 %d 件 ===\n' "${caught}" "${missed}"

applied=$((caught + missed))
if [ "${applied}" -ne "${EXPECTED_MUTATIONS}" ]; then
  echo "ERROR: 変異の実行数が想定と違います（${applied} 件 / 期待 ${EXPECTED_MUTATIONS} 件）" >&2
  echo "       壊し方を増減したら EXPECTED_MUTATIONS も更新すること" >&2
  exit 1
fi
if [ "${missed}" -ne 0 ]; then
  exit 1
fi
