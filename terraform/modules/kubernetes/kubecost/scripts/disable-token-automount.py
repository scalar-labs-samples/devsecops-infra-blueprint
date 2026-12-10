#!/usr/bin/env python3
"""
Helm postrender: 引数で名指しした Deployment の Pod に automountServiceAccountToken: false を足す。

kubecost chart（3.2.4）は frontend を aggregator と同じ SA（kubecost ns の Secret / ConfigMap を
書ける Role 付き）で動かし、local-store は default SA で動かす。どちらも API を呼ばないが、
chart に automount を切るキーが無いため、描画後のマニフェストを書き換える。

引数: 対象 Deployment の metadata.name（1 個以上）
標準入力 / 標準出力: Helm postrender プロトコル（マニフェスト一式）

依存: 標準ライブラリのみ（CI イメージに PyYAML が無い）。対象が見つからない・形が想定と違う・
既に automountServiceAccountToken がある場合はエラーで止める（chart 更新で黙って空振りさせない）。
"""
import re
import sys

KEY = "automountServiceAccountToken"


def patch(doc, name):
    # Deployment の Pod spec は "  template:" 直下の "    spec:"（helm の描画はインデント 2 固定）。
    m = re.search(r"^  template:[ \t]*\n(?:(?!  \S).*\n)*?(    spec:[ \t]*\n)", doc, re.MULTILINE)
    if not m:
        raise ValueError(f"Deployment '{name}' に spec.template.spec が見つかりません")
    if re.search(rf"^      {KEY}:", doc, re.MULTILINE):
        raise ValueError(f"Deployment '{name}' には既に {KEY} があります。chart が対応したならこの postrender を外してください")
    end = m.end(1)
    return doc[:end] + f"      {KEY}: false\n" + doc[end:]


def main():
    targets = sys.argv[1:]
    if not targets:
        sys.stderr.write("usage: disable-token-automount.py <deployment name>...\n")
        sys.exit(1)

    docs = re.split(r"(?m)^---[ \t]*\n", sys.stdin.read())
    found = {t: 0 for t in targets}
    try:
        for i, doc in enumerate(docs):
            if not re.search(r"^kind: Deployment[ \t]*$", doc, re.MULTILINE):
                continue
            n = re.search(r"^metadata:[ \t]*\n(?:(?!\S).*\n)*?  name: ['\"]?([^'\"\s]+)", doc, re.MULTILINE)
            if n and n.group(1) in found:
                found[n.group(1)] += 1
                docs[i] = patch(doc, n.group(1))
    except ValueError as e:
        sys.stderr.write(f"ERROR: {e}\n")
        sys.exit(1)

    bad = {t: c for t, c in found.items() if c != 1}
    if bad:
        sys.stderr.write(
            f"ERROR: 対象 Deployment がちょうど 1 個ずつ見つかりません: {bad}。"
            "chart のバージョンアップで名前が変わっていないか確認してください\n"
        )
        sys.exit(1)

    sys.stdout.write("---\n".join(docs))


if __name__ == "__main__":
    main()
