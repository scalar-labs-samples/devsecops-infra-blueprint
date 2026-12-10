#!/usr/bin/env sh
# terraform apply の前に、このパイプラインのコミットが今の main の先頭かを確かめる。
#
# apply ジョブは押したパイプラインのコミットで plan し直してから apply するので、古いパイプラインの
# apply を押すと、後から main に入った変更を destroy する。environment: の「Prevent outdated
# deployment jobs」は、新しいパイプラインの apply が開始した後にしか効かない。その前の隙間をここで塞ぐ。
#
# 使い方: .gitlab-ci.yml の .apply_guard.main_head_check から、apply ジョブの script: の先頭で呼ぶ。
#   CI_REPOSITORY_URL（job token 付きの clone URL）と CI_COMMIT_SHA は GitLab が渡す。
#   トークンを足さずに main の先頭を読める。
# テスト: scripts/tests/check-main-head.spec.sh（git をスタブして判定を固定する）
set -eu

die() { echo "ERROR: $*" >&2; exit 1; }

[ -n "${CI_REPOSITORY_URL:-}" ] || die "CI_REPOSITORY_URL が空です。GitLab CI のジョブの中で実行してください。"
[ -n "${CI_COMMIT_SHA:-}" ] || die "CI_COMMIT_SHA が空です。GitLab CI のジョブの中で実行してください。"

# 読めなかった（認証・ネットワーク）と、読めたが先頭が違う、を分ける。前者は新しいパイプラインを
# 作っても直らないので、同じ案内を出すと誤誘導になる。
rc=0
out=$(GIT_TERMINAL_PROMPT=0 git ls-remote "${CI_REPOSITORY_URL}" refs/heads/main) || rc=$?
if [ "${rc}" -ne 0 ]; then
  die "main の先頭を読めませんでした（git ls-remote が ${rc} で終了）。ジョブを retry し、続くなら Runner から GitLab への到達性と job token を確認してください。"
fi

# 期待する形は「<40桁の sha><TAB>refs/heads/main」の1行だけ。0行や別の形は、読めたことにしない。
main_head=$(printf '%s\n' "${out}" | awk -F '\t' '$2 == "refs/heads/main" { print $1 }')
case "${main_head}" in
  *[!0-9a-f]* | "")
    die "main の先頭を読めませんでした（git ls-remote の出力が想定と違います: '${out}'）。"
    ;;
esac
[ "${#main_head}" -eq 40 ] || die "main の先頭を読めませんでした（sha が40桁ではありません: '${main_head}'）。"

if [ "${main_head}" != "${CI_COMMIT_SHA}" ]; then
  echo "ERROR: このパイプラインのコミット ${CI_COMMIT_SHA} は main の先頭 ${main_head} ではありません。" >&2
  echo "       古いコミットで apply すると、後から main に入った変更を destroy します。" >&2
  echo "       main で Run pipeline から新しいパイプラインを作り、そこから apply してください。" >&2
  exit 1
fi

echo "check-main-head: ${CI_COMMIT_SHA} は main の先頭です"
