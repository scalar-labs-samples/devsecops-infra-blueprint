#!/usr/bin/env python3
"""GitLab Runner の作成・格納・検査（scripts/lib/gitlab-runner.sh の実体）。

AWS test の setup-test.sh と GCP test の setup-gcp-test.sh が共有する。設計は
設計の説明は docs/gcp/design/ci.md。

HTTP は標準ライブラリの urllib だけで行い、curl を使わない。PAT は環境変数
GITLAB_API_TOKEN でこのプロセスにだけ渡る（プロセスの引数と違って ps に出ない）。
Runner の認証 token は「作成 → 格納コマンドの標準入力 → 失敗時の削除」を 1 つの
プロセスの中で完結させ、標準出力・標準エラー・ログに一度も出さない。

終了コード: 0 = 成立 / 1 = 成立しない（待てば変わりうる状態を含む）/ 2 = 入力や環境が
不正で待っても直らない（時刻を解けない・tfvars を読めない・引数が足りない・GitLab API の
401/403 など）。
"""
import argparse
import calendar
import json
import os
import re
import shutil
import subprocess
import sys
import tempfile
import urllib.error
import urllib.parse
import urllib.request

HTTP_TIMEOUT = 20
STORE_TIMEOUT = 120
# --store-via-file で、格納コマンドの引数のうち一時ファイルの場所に置き換える目印。
FILE_PLACEHOLDER = "@@FILE@@"
# 作成した Runner の maintenance_note。検査が「別の置き場を名指しする Runner」を除くために読む。
NOTE_PREFIX = "setup スクリプトが作成。置き場: "
NOTE_RE = re.compile(r"置き場:\s*(\S+)")
# POST /user/runners の API 文書は Owner を要求すると書くが、Maintainer の PAT で作れることを
# 実測した（UI の手順書も Maintainer）。
MAINTAINER = 40


class ApiError(Exception):
    """GitLab API が成功を返さなかった。表示するのは HTTP ステータスと message だけ。"""

    def __init__(self, method, path, status, message):
        super().__init__("%s %s → HTTP %s%s" % (method, path, status, (": " + message) if message else ""))
        self.status = status
        self.path = path

    def permanent(self):
        """待っても直らない失敗か。401/403 は PAT の失効・権限不足。プロジェクトの 404 は見えないか ID 違い。
        Runner の個別取得の 404 は一覧と取得の間に消えただけのことがあるので、待てば変わりうる側に置く。"""
        return self.status in (401, 403) or (self.status == 404 and self.path.startswith("/projects/"))


class InputError(Exception):
    """待っても直らない入力・環境の不正。終了コード 2。"""


def eprint(*args):
    print(*args, file=sys.stderr)


# ---------------------------------------------------------------- 時刻

_TS = re.compile(
    r"^(\d{4})-(\d{2})-(\d{2})[T ](\d{2}):(\d{2}):(\d{2})(?:\.(\d+))?\s*(Z|[+-]\d{2}:?\d{2})$"
)


def parse_time(value):
    """ISO 8601（Z / ±hh:mm / ±hhmm）か epoch 秒を、UTC の epoch 秒（float）にする。

    文字列の順序では比べない（`-07:00` 付きと `Z` 付きは辞書順と時刻順が逆になりうる）。
    オフセットの無い値は解釈を決められないので受け付けない（「比べられないので通す」にしない）。
    """
    v = str(value).strip()
    if re.fullmatch(r"\d+(\.\d+)?", v):
        return float(v)
    m = _TS.match(v)
    if not m:
        raise InputError("時刻を解けません: %r（ISO 8601 のオフセット付きか epoch 秒のみ受け付けます）" % (value,))
    y, mo, d, h, mi, s, frac, tz = m.groups()
    sec = calendar.timegm((int(y), int(mo), int(d), int(h), int(mi), int(s), 0, 0, 0))
    if frac:
        sec += float("0." + frac)
    if tz == "Z":
        offset = 0
    else:
        sign = 1 if tz[0] == "+" else -1
        digits = tz[1:].replace(":", "")
        offset = sign * (int(digits[:2]) * 3600 + int(digits[2:]) * 60)
    return sec - offset


# ---------------------------------------------------------------- HTTP

def _base():
    """PAT を付けて送る先。https だけを受け付ける（http は spec の偽の GitLab が待つループバックだけ）。
    file:// などを通すと、urllib がローカルのファイルを読む。"""
    base = os.environ.get("GITLAB_API_URL", "")
    if not base:
        raise InputError("GITLAB_API_URL が未設定です")
    u = urllib.parse.urlparse(base)
    if not u.hostname or not (u.scheme == "https" or (u.scheme == "http" and u.hostname in ("127.0.0.1", "localhost"))):
        raise InputError("GITLAB_API_URL は https の URL にしてください: %r" % base)
    return base.rstrip("/")


def _message(raw):
    """エラー応答から表示してよい部分（message / error）だけを取る。本文は出さない（token を含みうる）。"""
    try:
        data = json.loads(raw.decode("utf-8", "replace"))
    except ValueError:
        return ""
    if isinstance(data, dict):
        msg = data.get("message") or data.get("error") or ""
        if isinstance(msg, (dict, list)):
            msg = json.dumps(msg, ensure_ascii=False)
        return str(msg)[:200]
    return ""


def api(method, path, body=None, params=None, auth=True, form=None):
    """(status, headers, json) を返す。2xx 以外は ApiError。"""
    url = _base() + path
    if params:
        url += "?" + urllib.parse.urlencode(params)
    data = None
    headers = {}
    if body is not None:
        data = json.dumps(body).encode("utf-8")
        headers["Content-Type"] = "application/json"
    elif form is not None:
        data = urllib.parse.urlencode(form).encode("utf-8")
        headers["Content-Type"] = "application/x-www-form-urlencoded"
    if auth:
        token = os.environ.get("GITLAB_API_TOKEN", "")
        if not token:
            raise InputError("GITLAB_API_TOKEN が未設定です")
        headers["PRIVATE-TOKEN"] = token
    req = urllib.request.Request(url, data=data, method=method, headers=headers)
    try:
        # URL は _base() が https（と spec のループバック）に限っている（bandit B310 の誤検知）。
        # ID 付きの nosemgrep は、レポートに出る ID とルール本体の ID が違い効くか確かめられないので付けない。
        with urllib.request.urlopen(req, timeout=HTTP_TIMEOUT) as resp:  # nosemgrep
            raw = resp.read()
            status, hdrs = resp.status, resp.headers
    except urllib.error.HTTPError as e:
        raise ApiError(method, path, e.code, _message(e.read()))
    except (urllib.error.URLError, OSError) as e:
        raise ApiError(method, path, 0, "接続できません（%s）" % type(e).__name__)
    payload = None
    if raw:
        try:
            payload = json.loads(raw.decode("utf-8"))
        except ValueError:
            raise ApiError(method, path, status, "応答が JSON ではありません")
    return status, hdrs, payload


def paginate(path, params):
    """X-Next-Page を辿って全ページを読む。"""
    out, page = [], 1
    while True:
        p = dict(params)
        p["per_page"] = 100
        p["page"] = page
        _, hdrs, data = api("GET", path, params=p)
        if not isinstance(data, list):
            raise ApiError("GET", path, 200, "応答が一覧ではありません")
        out.extend(data)
        nxt = (hdrs.get("X-Next-Page") or "").strip()
        if not nxt:
            return out
        page = int(nxt)


# ---------------------------------------------------------------- access（事前検査）

def project_label(pid):
    """表示用のパス。引けなければ ID だけ（表示のために止まらない）。"""
    try:
        _, _, data = api("GET", "/projects/%s" % pid, params={"simple": "true"})
        return "%s（ID %s）" % (data.get("path_with_namespace", "?"), pid)
    except ApiError:
        return "ID %s" % pid


def cmd_access(args):
    projects = [int(x) for x in args.projects.split(",") if x]
    if not projects:
        raise InputError("--projects が空です")
    problems = []
    _, _, me_pat = api("GET", "/personal_access_tokens/self")
    scopes = me_pat.get("scopes") or []
    # api だけを受け付ける。create_runner は作成しかできず、続く読み取り（/user・メンバー・
    # /runners/:id。公式では read_api / manage_runner が要る）で落ちる。細かいスコープの組は未実測。
    if "api" not in scopes:
        problems.append(
            "PAT のスコープに api がありません（現在: %s）。Runner の作成と検査には api が要ります" % (",".join(scopes) or "なし")
        )
    _, _, me = api("GET", "/user")
    uid = me["id"]
    for pid in projects:
        try:
            _, _, member = api("GET", "/projects/%s/members/all/%s" % (pid, uid))
        except ApiError as e:
            if e.status == 404:
                # メンバーでないプロジェクトは 404。権限不足として数えて列挙を続ける。
                problems.append("%s: メンバーではありません（Maintainer 以上が要ります）" % project_label(pid))
                continue
            raise  # 401・5xx など。列挙を中断して止まる。
        level = member.get("access_level", 0)
        if level < MAINTAINER:
            problems.append("%s: access_level が %s です（Maintainer = 40 以上が要ります）" % (project_label(pid), level))
    if problems:
        eprint("Runner を作る前提を満たしていません（足りないものを全部列挙します）:")
        for line in problems:
            eprint("  - " + line)
        return 1
    print("OK PAT のスコープと %d プロジェクトの権限（Maintainer 以上）を確認しました" % len(projects))
    return 0


def cmd_project_label(args):
    print(project_label(args.project))
    return 0


# ---------------------------------------------------------------- create（作成と格納と巻き戻し）

def _scrub(text, secret):
    return text.replace(secret, "****") if secret else text


def cmd_create(args, store_cmd):
    if not store_cmd:
        raise InputError("格納コマンドが指定されていません（-- の後ろに書く）")
    if args.store_via_file and not any(FILE_PLACEHOLDER in a for a in store_cmd):
        # Runner を作ってから気づくと、token を渡せないまま Runner が残る。作る前に止める。
        raise InputError("--store-via-file には、格納コマンドの引数に %s が要ります" % FILE_PLACEHOLDER)
    tags = [t for t in args.tags.split(",") if t]
    if not tags:
        raise InputError("--tags が空です")
    body = {
        "runner_type": "project_type",
        "project_id": int(args.project),
        "description": args.description,
        "maintenance_note": NOTE_PREFIX + args.store,
        "tag_list": tags,
        "run_untagged": False,
    }
    status, _, data = api("POST", "/user/runners", body=body)
    token = (data or {}).get("token", "")
    rid = (data or {}).get("id")
    if status != 201 or not rid or not token.startswith("glrt-"):
        # token が応答に無い・形が違う場合に、残った Runner を放置しない。
        eprint("Runner の作成に失敗しました（HTTP %s。応答に id / glrt- token がありません）" % status)
        if rid and token:
            _delete_runner(token, rid)
        return 1

    if args.store_json_field:
        base = json.loads(args.store_json_base) if args.store_json_base else {}
        base[args.store_json_field] = token
        payload = json.dumps(base).encode("utf-8")
    else:
        payload = token.encode("utf-8")  # 末尾に改行を入れない（そのまま登録 token になる）

    ok, err_text = _run_store(store_cmd, payload, args.store_via_file)

    if ok:
        print("created id=%s project=%s" % (rid, args.project))
        return 0

    eprint("token の格納に失敗しました。作った Runner（id %s）を削除します" % rid)
    if err_text.strip():
        eprint(_scrub(err_text, token).rstrip()[:1000])
    if _delete_runner(token, rid):
        eprint("Runner（id %s）を削除しました。原因を直して流し直してください" % rid)
    else:
        eprint(
            "Runner（id %s）の削除にも失敗しました。GitLab（プロジェクト ID %s の Settings > CI/CD > Runners）から"
            "手で削除してください。残っても token が無いので使えず、次の検査では「古い Runner」として一覧に出ます" % (rid, args.project)
        )
    return 1


def _run_store(store_cmd, payload, via_file):
    """格納コマンドに payload を渡す。(成功したか, 標準エラー) を返す。

    既定は標準入力。via_file のときは、標準入力を読めないコマンド向けに権限 600 の一時ファイル
    （mkstemp）へ書き、引数の FILE_PLACEHOLDER を file://<パス> に置き換える。引数に載るのは
    パスだけで、token は載らない。一時ファイルは成否に関わらず必ず消す。
    """
    path = None
    try:
        if via_file:
            fd, path = tempfile.mkstemp(prefix="glr-store-")  # 権限 600 で作られる
            with os.fdopen(fd, "wb") as f:
                f.write(payload)
            cmd = [a.replace(FILE_PLACEHOLDER, "file://" + path) for a in store_cmd]
            proc = subprocess.run(cmd, stdout=subprocess.PIPE, stderr=subprocess.PIPE, timeout=STORE_TIMEOUT)
        else:
            proc = subprocess.run(
                store_cmd, input=payload, stdout=subprocess.PIPE, stderr=subprocess.PIPE, timeout=STORE_TIMEOUT
            )
        return proc.returncode == 0, proc.stderr.decode("utf-8", "replace")
    except (OSError, subprocess.TimeoutExpired) as e:
        return False, "格納コマンドを実行できませんでした（%s）" % type(e).__name__
    finally:
        if path:
            try:
                os.unlink(path)
            except OSError:
                pass


def _delete_runner(token, rid):
    """その Runner 自身の token で削除する（2026-10-01 実測: Maintainer の PAT で作った Runner を削除できた）。"""
    try:
        api("DELETE", "/runners", form={"token": token}, auth=False)
        return True
    except ApiError as e:
        eprint(_scrub(str(e), token))
        return False


# ---------------------------------------------------------------- targets / read-config

def _run_console(directory):
    src_vars = os.path.join(directory, "variables.tf")
    src_tfvars = os.path.join(directory, "terraform.tfvars")
    for f in (src_vars, src_tfvars):
        if not os.access(f, os.R_OK):
            raise InputError("%s を読めません" % f)
    if not shutil.which("terraform"):
        raise InputError("terraform が見つかりません")
    with tempfile.TemporaryDirectory() as tmp:
        shutil.copy(src_vars, tmp)
        shutil.copy(src_tfvars, tmp)
        proc = subprocess.run(
            ["terraform", "-chdir=" + tmp, "console"],
            input=b"jsonencode(var.gitlab_runner)\n",
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            timeout=120,
        )
    out = proc.stdout.decode("utf-8", "replace")
    err = proc.stderr.decode("utf-8", "replace")
    # 終了コードだけでは足りない: validation の違反はエラーを標準エラーに出したまま終了コード 0 で
    # 値を返し、警告は標準出力に値より前に出る（Terraform 1.14.8 で実測）。どれも止める理由にする。
    if proc.returncode != 0:
        raise InputError("terraform console が終了コード %d で終了しました:\n%s" % (proc.returncode, err.strip() or out.strip()))
    if err.strip():
        raise InputError("terraform console が標準エラーに出力しました（validation の違反の可能性）:\n%s" % err.strip())
    lines = [ln for ln in out.splitlines() if ln.strip()]
    if len(lines) != 1:
        raise InputError("terraform console の標準出力が 1 行ではありません（警告が混ざった可能性）:\n%s" % out.strip())
    try:
        return json.loads(json.loads(lines[0]))  # jsonencode の結果は HCL の文字列として出る
    except (ValueError, TypeError):
        raise InputError("terraform console の出力を JSON として解けません: %s" % lines[0][:200])


def cmd_read_config(args):
    print(json.dumps(_run_console(args.dir), ensure_ascii=False))
    return 0


def _build_targets(config, primary_store, primary_project, description, tags):
    runners = config.get("extra_runners")
    if not isinstance(runners, list):
        raise InputError("var.gitlab_runner に extra_runners（list）がありません")
    if not primary_store:
        raise InputError("primary の置き場を決められません")
    targets = [
        {"store": primary_store, "project_id": int(primary_project), "description": description, "tags": tags, "primary": True}
    ]
    for r in runners:
        try:
            store, pid = r["token_store"], int(r["gitlab_project_id"])
        except (KeyError, TypeError, ValueError):
            raise InputError("extra_runners の要素に token_store / gitlab_project_id がありません: %r" % (r,))
        targets.append({"store": store, "project_id": pid, "description": description, "tags": tags, "primary": False})
    # primary のプロジェクトは tfvars に無いので、extra_runners とのぶつかりはここで見る。
    for key in ("store", "project_id"):
        seen = {}
        for t in targets:
            if t[key] in seen:
                raise InputError("%s が重複しています: %s（primary と extra_runners を含む）" % (key, t[key]))
            seen[t[key]] = True
    return targets


def cmd_targets(args):
    config = json.load(sys.stdin)
    if bool(args.primary_store) == bool(args.primary_store_key):
        raise InputError("--primary-store と --primary-store-key はどちらか一方だけ指定する")
    primary = args.primary_store or config.get(args.primary_store_key)
    tags = [t for t in args.tags.split(",") if t]
    targets = _build_targets(config, primary, args.primary_project, args.description, tags)
    if args.format == "json":
        print(json.dumps(targets, ensure_ascii=False))
    else:
        for t in targets:
            print("\t".join([t["store"], str(t["project_id"]), t["description"], ",".join(t["tags"])]))
    return 0


# ---------------------------------------------------------------- verify

def _runner_detail(rid):
    _, _, d = api("GET", "/runners/%s" % rid)
    return d


def _check_project(target, instance_created):
    """(ok, lines, stale_ids, versions, permanent) を返す。lines は人に見せる説明。
    permanent は待っても直らない失敗（paused は人が解除しない限り直らない）。"""
    pid, store = target["project_id"], target["store"]
    want_tags = set(target["tags"])
    candidates = []
    for r in paginate("/projects/%s/runners" % pid, {"type": "project_type"}):
        if r.get("description") != target["description"]:
            continue
        d = _runner_detail(r["id"])
        if set(d.get("tag_list") or []) != want_tags:
            continue
        m = NOTE_RE.search(d.get("maintenance_note") or "")
        if m and m.group(1) != store:
            continue  # 別の置き場を名指しする Runner は対象外
        candidates.append(d)
    if not candidates:
        return False, ["Runner が居ません（description=%s, tags=%s）" % (target["description"], ",".join(sorted(want_tags)))], [], [], False
    sel = max(candidates, key=lambda d: d["id"])
    if sel.get("paused") or sel.get("active") is False:
        return False, [
            "Runner id %s が paused です。paused だと online と表示されてもジョブを取りません" % sel["id"],
            "待っても直らないので止めます。GitLab の Settings > CI/CD > Runners で一時停止を解除してから流し直してください",
        ], [], [], True
    managers = paginate("/runners/%s/managers" % sel["id"], {})
    hits = [
        m for m in managers
        if m.get("status") == "online" and parse_time(m["created_at"]) >= instance_created
    ]
    if not hits:
        latest = max((m["created_at"] for m in managers), key=parse_time, default="なし")
        return False, [
            "置き場 %s の token に対応する Runner（id %s）に、今のインスタンスの online な manager がありません"
            "（manager %d 件、最新の created_at: %s）" % (store, sel["id"], len(managers), latest),
            "その Runner が置き場の token でないなら（格納と削除の両方に失敗して残った Runner など）、GitLab から消してから流し直してください",
        ], [], [], False
    stale = sorted(d["id"] for d in candidates if d["id"] != sel["id"])
    versions = sorted({m.get("version") or "" for m in hits})
    return True, ["Runner id %s の manager が online です" % sel["id"]], stale, versions, False


def cmd_verify(args):
    with open(args.spec) as f:
        targets = json.load(f)
    if not targets:
        raise InputError("検査対象が 0 件です（一覧が空のまま合格にしない）")
    instance_created = parse_time(args.instance_created)
    all_ok = True
    any_permanent = False
    for t in targets:
        try:
            ok, lines, stale, versions, permanent = _check_project(t, instance_created)
        except ApiError as e:
            if e.permanent():
                # 待っても直らないので 2 で止める。1 にすると上限まで待ってから、原因をインスタンス側と取り違える。
                raise InputError(
                    "GitLab API が待っても直らない失敗を返しました: %s\n"
                    "PAT の失効、またはプロジェクト ID %s で Maintainer 以上でないことを確認してください"
                    % (e, t["project_id"])
                )
            ok, lines, stale, versions, permanent = False, ["GitLab API を読めません: %s" % e], [], [], False
        head = "project=%s store=%s" % (t["project_id"], t["store"])
        if ok:
            print("OK %s %s" % (head, lines[0]))
            for v in versions:
                print("VERSION %s value=%s" % (head, v))
            if stale:
                print("STALE %s ids=%s" % (head, ",".join(str(i) for i in stale)))
        else:
            all_ok = False
            any_permanent = any_permanent or permanent
            print("NG %s %s" % (head, lines[0]))
            for extra in lines[1:]:
                print("NG-HINT %s" % extra)
    if any_permanent:
        return 2  # 全プロジェクトの結果を出してから、待たずに止める
    return 0 if all_ok else 1


# ---------------------------------------------------------------- 時刻の比較

def cmd_after(args):
    """A が B より後なら 0。"""
    return 0 if parse_time(args.a) > parse_time(args.b) else 1


def cmd_newer(args):
    """--store NAME=TIME のうち、--than より後に書かれた置き場を列挙する。1 つでもあれば 1。"""
    than = parse_time(args.than)
    newer = []
    for item in args.store:
        name, sep, ts = item.partition("=")
        if not sep or not name or not ts:
            raise InputError("--store は NAME=TIME の形で指定する: %r" % item)
        if parse_time(ts) > than:
            newer.append(name)
    for n in newer:
        print(n)
    return 1 if newer else 0


# ---------------------------------------------------------------- main

def build_parser():
    p = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    sub = p.add_subparsers(dest="cmd", required=True)

    a = sub.add_parser("access", help="PAT のスコープと対象プロジェクトの権限を確かめる")
    a.add_argument("--projects", required=True, help="プロジェクト ID のカンマ区切り")

    c = sub.add_parser("create", help="Runner を作り、token を格納コマンドの標準入力に渡す（-- の後ろに格納コマンド）")
    c.add_argument("--project", required=True)
    c.add_argument("--tags", required=True)
    c.add_argument("--description", required=True)
    c.add_argument("--store", required=True, help="token の置き場の名前（maintenance_note に書く）")
    c.add_argument("--store-json-field", help="格納コマンドの標準入力を JSON にして、このキーに token を入れる")
    c.add_argument("--store-json-base", help="--store-json-field と組で、JSON の他のキー（JSON 文字列）")
    c.add_argument("--store-via-file", action="store_true",
                   help="標準入力でなく権限 600 の一時ファイルで渡す（格納コマンドの引数の %s を file://<パス> に置き換える）" % FILE_PLACEHOLDER)

    pl = sub.add_parser("project-label", help="プロジェクトの表示名（パス + ID）。引けなければ ID だけ")
    pl.add_argument("--project", required=True)

    r = sub.add_parser("read-config", help="環境ルートの var.gitlab_runner を terraform console で読み、JSON で出す")
    r.add_argument("--dir", required=True)

    t = sub.add_parser("targets", help="read-config の JSON（標準入力）から検査・作成の対象一覧を作る")
    t.add_argument("--primary-store")
    t.add_argument("--primary-store-key", help="config の中で primary の置き場を持つキー")
    t.add_argument("--primary-project", required=True)
    t.add_argument("--description", required=True)
    t.add_argument("--tags", required=True)
    t.add_argument("--format", choices=["json", "tsv"], default="tsv")

    v = sub.add_parser("verify", help="プロジェクトごとに、今のインスタンスが登録した Runner が online か検査する")
    v.add_argument("--spec", required=True, help="targets --format json の出力ファイル")
    v.add_argument("--instance-created", required=True)

    af = sub.add_parser("after", help="時刻 A が B より後なら 0")
    af.add_argument("a")
    af.add_argument("b")

    n = sub.add_parser("newer", help="--than より後に書かれた置き場を列挙する")
    n.add_argument("--than", required=True)
    n.add_argument("--store", action="append", default=[], help="NAME=TIME（繰り返し可）")
    return p


def main(argv):
    argv = list(argv)
    store_cmd = []
    if "--" in argv:
        i = argv.index("--")
        argv, store_cmd = argv[:i], argv[i + 1:]
    args = build_parser().parse_args(argv)
    try:
        if args.cmd == "access":
            return cmd_access(args)
        if args.cmd == "create":
            return cmd_create(args, store_cmd)
        if args.cmd == "project-label":
            return cmd_project_label(args)
        if args.cmd == "read-config":
            return cmd_read_config(args)
        if args.cmd == "targets":
            return cmd_targets(args)
        if args.cmd == "verify":
            return cmd_verify(args)
        if args.cmd == "after":
            return cmd_after(args)
        if args.cmd == "newer":
            return cmd_newer(args)
    except InputError as e:
        eprint("ERROR: %s" % e)
        return 2
    except ApiError as e:
        eprint("ERROR: GitLab API: %s" % e)
        return 2
    return 2


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
