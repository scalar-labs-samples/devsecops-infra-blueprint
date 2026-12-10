#!/bin/bash
# 変異テストの全件実行（.gitlab-ci.yml の setup_test_mutation_full）の結果をまとめ、
# Slack の本文にする。CI のジョブの中に書くと手元で試せず spec からも見えないため、
# ここに切り出して setup-gcp-test.spec.sh で偽のログから 1 通りずつ確かめる。
#
# 使用方法:
#   mutation-full-report.sh summarize <ログ> <終了コード>
#       変異テストのログから、結果のファイルの中身を標準出力に出す（1 行 1 項目）。
#       ログは全件実行のジョブが 1 本ごとに「### mutation-full: <名前>」と
#       「### mutation-full: <名前> rc=<終了コード>」で区切ったもの。
#         rc=<終了コード>                         ジョブ全体（最初に落ちた 1 本のもの）
#         caught=<検知> / missed=<見逃し>         集計の行がある分の合計。集計の行が 1 つも無ければ出さない
#         part=<名前> rc=<rc> caught=<検知> missed=<見逃し>
#                                                 1 本ごと。集計の行が無ければ caught= と missed= は空
#         miss=<名前>: <変異の名前>               見逃した変異ごと
#         error=<名前>: <ERROR の行>              ERROR で始まる行ごと（区切りより前の行は名前なし）
#       集計の行は 2 つの形を読む。setup-gcp-test / setup-test の「=== 検知 N 件 / 見逃し M 件 ===」と、
#       gitlab-runner の「検知 N / 見逃し M / 適用できず K（変異 T 件）」。
#       変異テストの途中で script が切れたときは、summarize は呼ばれず、ジョブの after_script が
#       cut=<CI_JOB_STATUS> の 1 行と、切れた 1 本の見当が付けば last=<名前> を書く（rc の行が無いか rc が 0 でない最初の 1 本。先に別の 1 本が落ちていた夜はそちらを指すので、本文は「途中の可能性」と言う）
#       （RUNNER_SCRIPT_TIMEOUT の時間切れなら timedout）。
#   mutation-full-report.sh message <結果のファイル> <見出し> <パイプラインの URL>
#       結果のファイルから Slack の本文を標準出力に出す。cut= があれば「途中で切れた」を出し、
#       timedout とそれ以外（原因はジョブログで確かめる）で文言を分ける。
#       ファイルが無いときは「結果がありません」を出す（ジョブの timeout・Runner の停止・before_script の
#       失敗など。取り消したときは通知のジョブ自体が skipped になり、ここまで来ない）。
#
# 終了コード: 0 はまとめられた（本文が成功か失敗かは問わない）、2 は引数の誤り・ログを読めない。
# 通知のジョブは本文が失敗でも 0 で受け取り、そのまま Slack に送る。
set -uo pipefail

usage() {
  echo "使い方: $0 summarize <ログ> <終了コード> | message <結果のファイル> <見出し> <URL>" >&2
  exit 2
}

summarize() {
  local log="$1" rc="$2" esc
  [[ "$rc" =~ ^[0-9]+$ ]] || { echo "ERROR: 終了コードが数字ではありません: '${rc}'" >&2; exit 2; }
  [[ -r "$log" ]] || { echo "ERROR: ログを読めません: ${log}" >&2; exit 2; }
  esc=$'\033'
  printf 'rc=%s\n' "$rc"
  # 色のエスケープを外してから見る。変異テストは OK / MISS / ERROR を色付きで出す。
  # 区切りの行より前の行は名前の無い 1 本として数える（区切りを出さない呼び方でも集計を失わない）。
  sed "s/${esc}\[[0-9;]*m//g" "$log" | awk '
    function part(name) { if (!(name in seen)) { seen[name] = 1; order[++np] = name } cur = name }
    /^### mutation-full: [A-Za-z0-9_.-]+ rc=[0-9]+$/ { sub(/^rc=/, "", $4); prc[$3] = $4; next }
    /^### mutation-full: [A-Za-z0-9_.-]+$/ { part($3); next }
    /^=== 検知 [0-9]+ 件 \/ 見逃し [0-9]+ 件 ===$/ { if (cur == "") part(""); pc[cur] = $3; pm[cur] = $7; next }
    /^検知 [0-9]+ \/ 見逃し [0-9]+ \/ 適用できず [0-9]+（変異 [0-9]+ 件）$/ { if (cur == "") part(""); pc[cur] = $2; pm[cur] = $5; next }
    /^MISS / {
      line = $0; sub(/^MISS +/, "", line); sub(/ +← 壊したのにテストが通った$/, "", line)
      miss[++nm] = (cur == "" ? "" : cur ": ") line; next
    }
    /^ERROR[: ]/ { err[++ne] = (cur == "" ? "" : cur ": ") $0 }
    END {
      for (i = 1; i <= np; i++) if (order[i] in pc) { c += pc[order[i]]; m += pm[order[i]]; any = 1 }
      if (any) { print "caught=" c; print "missed=" m }
      for (i = 1; i <= np; i++) {
        n = order[i]
        if (n == "") continue
        printf "part=%s rc=%s caught=%s missed=%s\n", n, prc[n], pc[n], pm[n]
      }
      for (i = 1; i <= nm; i++) print "miss=" miss[i]
      for (i = 1; i <= ne; i++) print "error=" err[i]
    }'
}

# Slack の text では & < > が制御記法（<URL|名前>・<@ユーザー> など）になるので、文字として出すものは
# エスケープする。変異の名前には「envs/<env>.tfvars」「&& を ; にする」のように実際に入る。URL には当てない。
slack_escape() {
  sed -e 's/&/\&amp;/g' -e 's/</\&lt;/g' -e 's/>/\&gt;/g'
}

# part= の行から 1 つの値を取り出す。<結果のファイル> <名前> <キー>
part_field() {
  sed -n "s/^part=${2} //p" "$1" | tr ' ' '\n' | sed -n "s/^${3}=//p"
}

message() {
  local result="$1" title="$2" url="$3" rc caught missed errors cut last parts n p_rc p_caught p_missed
  local breakdown="" failed="" nocount=""
  title="$(printf '%s' "$title" | slack_escape)"
  if [[ ! -e "$result" ]]; then
    printf ':rotating_light: %s: 結果がありません。全件実行のジョブがジョブの timeout・Runner の停止などで途中で切れたか、変異テストを始める前に落ちた可能性があります。 %s\n' "$title" "$url"
    return 0
  fi
  [[ -r "$result" ]] || { echo "ERROR: 結果のファイルを読めません: ${result}" >&2; exit 2; }
  rc="$(sed -n 's/^rc=//p' "$result")"
  caught="$(sed -n 's/^caught=//p' "$result")"
  missed="$(sed -n 's/^missed=//p' "$result")"
  cut="$(sed -n 's/^cut=//p' "$result")"
  # 途中で切れたときに、どの 1 本の途中だったか（after_script が区切りの行から書く。.gitlab-ci.yml のコメント）。
  last="$(sed -n 's/^last=//p' "$result" | slack_escape)"
  parts="$(sed -n 's/^part=\([^ ]*\) .*/\1/p' "$result")"
  # 1 本ごとの内訳と、落ちた 1 本・集計の行が無い 1 本を拾う。
  for n in $parts; do
    p_rc="$(part_field "$result" "$n" rc)"
    p_caught="$(part_field "$result" "$n" caught)"
    p_missed="$(part_field "$result" "$n" missed)"
    breakdown+="${breakdown:+・}${n} ${p_caught:-?}"
    [[ -n "$p_caught" ]] || nocount+="${nocount:+・}${n}"
    if [[ "$p_rc" != "0" || ( -n "$p_missed" && "$p_missed" != "0" ) ]]; then
      failed+="${failed:+・}${n}（rc=${p_rc:-?}、見逃し ${p_missed:-?} 件）"
    elif [[ -z "$p_caught" ]]; then
      # 終了コードは 0 なのに集計の行が無い 1 本。見逃しの夜に、この 1 本が本文から消えないようにする。
      failed+="${failed:+・}${n}（rc=0、集計の行なし）"
    fi
  done
  if [[ "$cut" == "timedout" ]]; then
    # 集計の前に切れたので、検知・見逃しの件数は分からない。成功にも見逃しにも寄せない。
    printf ':rotating_light: %s: 全件実行が script の時間切れ（RUNNER_SCRIPT_TIMEOUT）で途中で切れました。検知・見逃しは分かりません。%sジョブの artifact の mutation-full.log でどこまで進んだかを見て、timeout か並べ方を見直してください。 %s\n' \
      "$title" "${last:+切れたのは ${last} の途中の可能性があります（rc が 0 でない最初の 1 本）。}" "$url"
  elif [[ -n "$cut" ]]; then
    # 時間切れ以外で、変異テストの途中で止まった。原因は実測していないので書かず、所要の見直しに向かわせない。
    printf ':rotating_light: %s: 全件実行が時間切れ以外の理由で途中で止まりました（CI_JOB_STATUS=%s）。検知・見逃しは分かりません。%s原因はジョブログで、どこまで進んだかは artifact の mutation-full.log で確かめてください。 %s\n' \
      "$title" "$(printf '%s' "$cut" | slack_escape)" "${last:+止まったのは ${last} の途中の可能性があります（rc が 0 でない最初の 1 本）。}" "$url"
  elif [[ "$rc" == "0" && -n "$caught" && "$missed" == "0" && -z "$nocount" ]]; then
    printf ':white_check_mark: %s: 全件 %s/%s 検知%s。 %s\n' "$title" "$caught" "$caught" "${breakdown:+（${breakdown}）}" "$url"
  elif [[ -n "$missed" && "$missed" != "0" ]]; then
    printf ':rotating_light: %s: 見逃し %s 件（検知 %s 件%s）。見逃した変異の対象ファイルを最後に変えた MR を探して直す。 %s\n' \
      "$title" "$missed" "$caught" "${failed:+。落ちたもの: ${failed}}" "$url"
    sed -n 's/^miss=/• /p' "$result" | slack_escape
    # 見逃しと同じ夜に別の 1 本が見逃し以外で落ちていたら、その ERROR の行も出す（見出しは見逃しに寄せる）。
    errors="$(sed -n 's/^error=//p' "$result" | head -5 | slack_escape)"
    [[ -z "$errors" ]] || printf '%s
' "$errors"
  elif [[ "$rc" == "0" ]]; then
    # 終了コードは 0 なのに集計の行が無い。変異テストの出力の形が変わったか、別のものを流した。
    printf ':rotating_light: %s: 終了コードは 0 ですが、検知・見逃しの集計の行がありません%s。ジョブの artifact の mutation-full.log を見てください。 %s\n' \
      "$title" "${nocount:+（${nocount}）}" "$url"
  else
    errors="$(sed -n 's/^error=//p' "$result" | head -5 | slack_escape)"
    printf ':rotating_light: %s: 終了コード %s で失敗しました（見逃しではありません%s）。 %s\n' \
      "$title" "${rc:-（不明）}" "${failed:+。落ちたもの: ${failed}}" "$url"
    printf '%s\n' "${errors:-ERROR の行がありません。ジョブの artifact の mutation-full.log を見てください。}"
  fi
}

case "${1:-}" in
  summarize) (( $# == 3 )) || usage; summarize "$2" "$3" ;;
  message) (( $# == 4 )) || usage; message "$2" "$3" "$4" ;;
  *) usage ;;
esac
