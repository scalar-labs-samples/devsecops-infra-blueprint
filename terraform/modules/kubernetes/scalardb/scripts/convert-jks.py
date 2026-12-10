#!/usr/bin/env python3
"""
RDS CA バンドル（PEM）を JKS 形式の truststore に変換する。
Terraform data "external" から呼ばれる。stdin から JSON を受け取り、stdout に JSON を返す。

入力 JSON:
  { "pem": "<PEM content>", "storepass": "<truststore password>" }

出力 JSON:
  { "jks_b64": "<base64 encoded JKS>", "cert_count": "<number of certs imported>" }
"""
import sys
import json
import subprocess
import tempfile
import os
import base64

try:
    data = json.load(sys.stdin)
except json.JSONDecodeError as e:
    sys.stderr.write(f"ERROR: 入力 JSON が不正です: {e}\n")
    sys.exit(1)

try:
    pem = data["pem"]
    storepass = data["storepass"]
except KeyError as e:
    sys.stderr.write(f"ERROR: 入力 JSON に必須キーがありません: {e}\n")
    sys.exit(1)

if not storepass:
    sys.stderr.write("ERROR: storepass が空です\n")
    sys.exit(1)

# PEM を証明書単位に分割（csplit を使わないのでクロスプラットフォーム対応）
certs = []
current = []
for line in pem.splitlines():
    if "-----BEGIN CERTIFICATE-----" in line:
        current = [line]
    elif "-----END CERTIFICATE-----" in line:
        current.append(line)
        certs.append("\n".join(current))
        current = []
    elif current:
        current.append(line)

if not certs:
    sys.stderr.write("ERROR: PEM に証明書が見つかりません\n")
    sys.exit(1)

with tempfile.TemporaryDirectory() as d:
    keystore = os.path.join(d, "truststore.jks")

    for i, cert in enumerate(certs):
        cert_file = os.path.join(d, f"cert-{i}.pem")
        with open(cert_file, "w") as f:
            f.write(cert)
        try:
            result = subprocess.run(
                [
                    "keytool", "-importcert", "-noprompt",
                    "-alias", f"rds-ca-{i}",
                    "-file", cert_file,
                    "-keystore", keystore,
                    "-storepass:env", "STORE_PASS",
                ],
                env={**os.environ, "STORE_PASS": storepass},
                capture_output=True,
                text=True,
            )
        except FileNotFoundError:
            sys.stderr.write("ERROR: keytool が見つかりません。JDK がインストールされているか確認してください\n")
            sys.exit(1)
        if result.returncode != 0:
            sys.stderr.write(f"ERROR: cert-{i} のインポートに失敗: {result.stderr}\n")
            sys.exit(1)

    with open(keystore, "rb") as f:
        jks_b64 = base64.b64encode(f.read()).decode()

print(json.dumps({"jks_b64": jks_b64, "cert_count": str(len(certs))}))
