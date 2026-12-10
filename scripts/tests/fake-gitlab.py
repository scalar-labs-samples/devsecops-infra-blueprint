#!/usr/bin/env python3
"""spec 用の GitLab API の偽物（scripts/lib/gitlab_runner.py の検査用）。

使い方: fake-gitlab.py <fixture.json> <state ディレクトリ>
起動すると空きポートを選び、<state>/port に書く。リクエストのたびに fixture を読み直すので、
spec は fixture を書き換えるだけで状態を変えられる。呼び出しは <state>/calls.log に残す。

実物と同じ制約を再現する（2026-10-01〜06 に other-project で実測した形）:
  - プロジェクトの Runner 一覧は tag_list も maintenance_note も返さない。個別取得で返る。
  - type=project_type を付けないと、一覧にインスタンス Runner（instance_runners）も混ざる。
  - ページ送りは X-Next-Page ヘッダー（fixture の page_size で強制できる）。
  - メンバーでないプロジェクトの members/all/:uid は 404。
  - DELETE /runners は本文の token（その Runner 自身の token）で認証する。

fixture のキー:
  pat            {"scopes": [...]}                       /personal_access_tokens/self
  user           {"id": N}                               /user
  projects       {"<id>": {"path": "...", "access_level": 40}}  access_level 無しはメンバーでない（404）
  runners        {"<id>": {"project_id", "description", "tag_list", "maintenance_note", "paused",
                           "active", "status"}}
  managers       {"<runner id>": [{"system_id", "created_at", "status", "version"}]}
  instance_runners  [{"id", "description", "status"}]    type 無しの一覧にだけ混ざる
  page_size      一覧の 1 ページの件数
  create         {"id": N, "token": "glrt-...", "status": 201}   POST /user/runners の応答
  delete_status  DELETE /runners の応答（既定 204）
  fail           {"GET /path": status}                    その呼び出しを指定のステータスで失敗させる
  pat_value      PAT の値。指定すると、違う値の PRIVATE-TOKEN は 401（どの PAT を使ったかを見る）
"""
import json
import os
import sys
import urllib.parse
from http.server import BaseHTTPRequestHandler, HTTPServer

FIXTURE, STATE = sys.argv[1], sys.argv[2]


def load():
    with open(FIXTURE) as f:
        return json.load(f)


def log(line):
    with open(os.path.join(STATE, "calls.log"), "a") as f:
        f.write(line + "\n")


class Handler(BaseHTTPRequestHandler):
    def log_message(self, *a):  # 標準エラーを汚さない
        pass

    def _send(self, status, body=None, headers=None):
        raw = b"" if body is None else json.dumps(body).encode()
        self.send_response(status)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(raw)))
        for k, v in (headers or {}).items():
            self.send_header(k, v)
        self.end_headers()
        self.wfile.write(raw)

    def _handle(self, method):
        fx = load()
        parsed = urllib.parse.urlparse(self.path)
        path = parsed.path[len("/api/v4"):] if parsed.path.startswith("/api/v4") else parsed.path
        q = dict(urllib.parse.parse_qsl(parsed.query))
        length = int(self.headers.get("Content-Length") or 0)
        raw = self.rfile.read(length) if length else b""
        key = "%s %s" % (method, path)
        has_pat = bool(self.headers.get("PRIVATE-TOKEN"))

        if key in fx.get("fail", {}):
            log("%s pat=%d FAIL" % (key, has_pat))
            return self._send(fx["fail"][key], {"message": "forced failure"})

        # DELETE /runners は PAT を要らない（本文の token が認証）。それ以外は PAT が無ければ 401。
        if not has_pat and key != "DELETE /runners":
            log("%s pat=0 401" % key)
            return self._send(401, {"message": "401 Unauthorized"})
        if has_pat and fx.get("pat_value") and self.headers.get("PRIVATE-TOKEN") != fx["pat_value"]:
            log("%s pat=wrong 401" % key)
            return self._send(401, {"message": "401 Unauthorized"})

        if key == "GET /personal_access_tokens/self":
            log(key)
            return self._send(200, fx.get("pat", {"scopes": ["api"]}))
        if key == "GET /user":
            log(key)
            return self._send(200, fx.get("user", {"id": 1}))

        m = path.split("/")
        # /projects/:id
        if method == "GET" and len(m) == 3 and m[1] == "projects":
            p = fx.get("projects", {}).get(m[2])
            log(key)
            if p is None:
                return self._send(404, {"message": "404 Project Not Found"})
            return self._send(200, {"id": int(m[2]), "path_with_namespace": p.get("path", "g/p")})
        # /projects/:id/members/all/:uid
        if method == "GET" and len(m) == 6 and m[1] == "projects" and m[3] == "members":
            p = fx.get("projects", {}).get(m[2], {})
            log(key)
            if "access_level" not in p:
                return self._send(404, {"message": "404 Not found"})
            return self._send(200, {"id": int(m[5]), "access_level": p["access_level"]})
        # /projects/:id/runners
        if method == "GET" and len(m) == 4 and m[1] == "projects" and m[3] == "runners":
            log("%s type=%s page=%s" % (key, q.get("type", ""), q.get("page", "1")))
            items = [
                {"id": int(rid), "description": r["description"], "status": r.get("status", "online"),
                 # 一覧は online（真偽値。非推奨だが今も返る）と status の両方を持つ。
                 "online": r.get("status", "online") == "online"}
                for rid, r in sorted(fx.get("runners", {}).items(), key=lambda kv: int(kv[0]))
                if str(r["project_id"]) == m[2]
            ]
            if q.get("type") != "project_type":
                items += fx.get("instance_runners", [])
            size = int(fx.get("page_size", q.get("per_page", 100)))
            page = int(q.get("page", 1))
            chunk = items[(page - 1) * size: page * size]
            nxt = str(page + 1) if page * size < len(items) else ""
            return self._send(200, chunk, {"X-Next-Page": nxt})
        # /runners/:id, /runners/:id/managers
        if method == "GET" and len(m) >= 3 and m[1] == "runners" and m[2].isdigit():
            r = fx.get("runners", {}).get(m[2])
            if len(m) == 3:
                log(key)
                if r is None:
                    return self._send(404, {"message": "404 Runner Not Found"})
                d = dict(r)
                d["id"] = int(m[2])
                d.setdefault("maintenance_note", None)
                return self._send(200, d)
            if len(m) == 4 and m[3] == "managers":
                log(key)
                return self._send(200, fx.get("managers", {}).get(m[2], []), {"X-Next-Page": ""})
        if key == "POST /user/runners":
            body = json.loads(raw or b"{}")
            log("%s pat=%d body=%s" % (key, has_pat, json.dumps(body, sort_keys=True, ensure_ascii=False)))
            c = fx.get("create", {"id": 101, "token": "glrt-FAKETOKEN", "status": 201})
            if c.get("status", 201) != 201:
                return self._send(c["status"], {"message": c.get("message", "create failed")})
            return self._send(201, {"id": c["id"], "token": c["token"], "token_expires_at": None})
        if key == "DELETE /runners":
            form = dict(urllib.parse.parse_qsl(raw.decode()))
            c = fx.get("create", {})
            log("DELETE /runners token_matches_created=%d pat=%d" % (form.get("token") == c.get("token"), has_pat))
            return self._send(fx.get("delete_status", 204))
        log("%s UNHANDLED" % key)
        return self._send(404, {"message": "unhandled in fake-gitlab: %s" % key})

    def do_GET(self):
        self._handle("GET")

    def do_POST(self):
        self._handle("POST")

    def do_DELETE(self):
        self._handle("DELETE")


if __name__ == "__main__":
    os.makedirs(STATE, exist_ok=True)
    srv = HTTPServer(("127.0.0.1", 0), Handler)
    with open(os.path.join(STATE, "port.tmp"), "w") as f:
        f.write(str(srv.server_address[1]))
    os.replace(os.path.join(STATE, "port.tmp"), os.path.join(STATE, "port"))
    srv.serve_forever()
