#!/usr/bin/env python3
"""
FRP 控制台后端服务（兼容 FRP 控制台 Android 1.7.5）
提供：
  - /console/api/login, logout, me
  - /console/api/machines, machines/<id>/(prepare|profile|credentials)
  - /console/api/terminals, terminals/open, terminals/<id>/(attach|disconnect)
  - /console/api/agent/machines
  - /console/stream (WebSocket 持久终端流，支持断线重连与回放)
  - /app/frp/latest.json (客户端版本检查)
"""

import asyncio
import base64
import collections
import hashlib
import hmac
import json
import os
import re
import secrets
import sqlite3
import time
from typing import Dict, Optional, Tuple

import aiohttp
from aiohttp import web
import asyncssh
from cryptography.fernet import Fernet, InvalidToken

# ================= 配置 =================
LISTEN_HOST = os.environ.get("CONSOLE_HOST", "127.0.0.1")
LISTEN_PORT = int(os.environ.get("CONSOLE_PORT", "7600"))
FRP_DOMAIN = os.environ.get("FRP_DOMAIN", "frp.193-22-152-186.sslip.io")
FRPS_API_BASE = os.environ.get("FRPS_API_BASE", "http://127.0.0.1:7501")
DASH_USER = os.environ.get("DASH_USER", "admin")
DASH_PWD_FILE = os.environ.get("DASH_PWD_FILE", "/etc/frp/.frps_dashboard_pwd")
DATA_DIR = os.environ.get("CONSOLE_DATA_DIR", "/var/lib/frp-console")
DB_PATH = os.path.join(DATA_DIR, "console.db")
KEY_PATH = os.path.join(DATA_DIR, "secret.key")
SESSION_COOKIE = "frp193_session"
SESSION_TTL = 30 * 86400
TICKET_TTL = 120
MAX_RING_CHUNKS = 2000
# ========================================


def get_dash_pwd() -> str:
    env_pwd = os.environ.get("DASH_PWD", "").strip()
    if env_pwd:
        return env_pwd
    try:
        with open(DASH_PWD_FILE, "r", encoding="utf-8") as f:
            return f.read().strip()
    except OSError:
        return "2274525371"


def init_fernet() -> Fernet:
    os.makedirs(DATA_DIR, mode=0o700, exist_ok=True)
    if os.path.exists(KEY_PATH):
        with open(KEY_PATH, "rb") as f:
            key = f.read().strip()
    else:
        key = Fernet.generate_key()
        with open(KEY_PATH, "wb") as f:
            f.write(key)
        os.chmod(KEY_PATH, 0o600)
    return Fernet(key)


FERNET = init_fernet()


def init_db() -> sqlite3.Connection:
    os.makedirs(DATA_DIR, mode=0o700, exist_ok=True)
    conn = sqlite3.connect(DB_PATH)
    conn.row_factory = sqlite3.Row
    conn.execute("PRAGMA journal_mode=WAL")
    conn.execute(
        """
        CREATE TABLE IF NOT EXISTS sessions (
            sid TEXT PRIMARY KEY,
            username TEXT NOT NULL,
            csrf TEXT NOT NULL,
            created_at REAL NOT NULL,
            expires_at REAL NOT NULL
        )
        """
    )
    conn.execute(
        """
        CREATE TABLE IF NOT EXISTS machines (
            id TEXT PRIMARY KEY,
            proxy_name TEXT NOT NULL,
            alias TEXT NOT NULL DEFAULT '',
            ssh_username TEXT NOT NULL DEFAULT '',
            username_source TEXT NOT NULL DEFAULT '',
            ssh_password_enc TEXT NOT NULL DEFAULT '',
            trusted_fingerprint TEXT NOT NULL DEFAULT '',
            updated_at REAL NOT NULL DEFAULT 0
        )
        """
    )
    conn.commit()
    return conn


DB = init_db()


def encrypt_text(plain: str) -> str:
    if not plain:
        return ""
    return FERNET.encrypt(plain.encode("utf-8")).decode("ascii")


def decrypt_text(enc: str) -> str:
    if not enc:
        return ""
    try:
        return FERNET.decrypt(enc.encode("ascii")).decode("utf-8")
    except (InvalidToken, Exception):
        return ""


def machine_id_for(proxy_name: str) -> str:
    return hashlib.sha256(proxy_name.encode("utf-8")).hexdigest()[:24]


def infer_platform(proxy_name: str, metadata: Optional[dict]) -> str:
    if metadata and isinstance(metadata, dict):
        p = str(metadata.get("platform", "")).lower()
        if "win" in p:
            return "windows"
        if "mac" in p or "darwin" in p:
            return "mac"
        if p:
            return "linux"
    low = proxy_name.lower()
    if low.startswith("win") or "windows" in low or "desktop-" in low:
        return "windows"
    if low.startswith("mac") or "macmini" in low or "macbook" in low or "darwin" in low:
        return "mac"
    return "linux"


async def fetch_frps_tcp_proxies() -> list:
    auth = aiohttp.BasicAuth(DASH_USER, get_dash_pwd())
    timeout = aiohttp.ClientTimeout(total=5)
    async with aiohttp.ClientSession(auth=auth, timeout=timeout) as sess:
        async with sess.get(f"{FRPS_API_BASE}/api/proxy/tcp") as resp:
            if resp.status != 200:
                return []
            data = await resp.json()
            return data.get("proxies", []) or []


def get_machine_row(mid: str) -> Optional[sqlite3.Row]:
    return DB.execute("SELECT * FROM machines WHERE id = ?", (mid,)).fetchone()


def upsert_machine_row(mid: str, proxy_name: str, **kwargs):
    row = get_machine_row(mid)
    now = time.time()
    if row is None:
        DB.execute(
            """
            INSERT INTO machines (id, proxy_name, alias, ssh_username, username_source,
                                  ssh_password_enc, trusted_fingerprint, updated_at)
            VALUES (?, ?, ?, ?, ?, ?, ?, ?)
            """,
            (
                mid,
                proxy_name,
                kwargs.get("alias", ""),
                kwargs.get("ssh_username", ""),
                kwargs.get("username_source", ""),
                kwargs.get("ssh_password_enc", ""),
                kwargs.get("trusted_fingerprint", ""),
                now,
            ),
        )
    else:
        fields = ["proxy_name = ?", "updated_at = ?"]
        vals = [proxy_name, now]
        for k in ("alias", "ssh_username", "username_source", "ssh_password_enc", "trusted_fingerprint"):
            if k in kwargs:
                fields.append(f"{k} = ?")
                vals.append(kwargs[k])
        vals.append(mid)
        DB.execute(f"UPDATE machines SET {', '.join(fields)} WHERE id = ?", vals)
    DB.commit()


async def list_enriched_machines() -> Tuple[list, int, int, int]:
    proxies = await fetch_frps_tcp_proxies()
    machines = []
    online_cnt = 0
    total_in = 0
    total_out = 0

    for p in proxies:
        name = p.get("name", "")
        if not name:
            continue
        conf = p.get("conf") or {}
        meta = conf.get("metadatas") or {}
        port = int(conf.get("remotePort") or 0)
        status = str(p.get("status", "")).lower()
        online = status == "online"
        if online:
            online_cnt += 1
        tin = int(p.get("todayTrafficIn") or 0)
        tout = int(p.get("todayTrafficOut") or 0)
        total_in += tin
        total_out += tout

        mid = machine_id_for(name)
        row = get_machine_row(mid)
        if row is None:
            upsert_machine_row(mid, name)
            row = get_machine_row(mid)

        platform = infer_platform(name, meta)
        saved_user = (row["ssh_username"] or "").strip()
        meta_user = str(meta.get("ssh_user", "")).strip()
        if saved_user:
            ssh_user = saved_user
            user_source = row["username_source"] or "verified"
        elif meta_user:
            ssh_user = meta_user
            user_source = "installer"
        else:
            ssh_user = ""
            user_source = ""

        has_pwd = bool(row["ssh_password_enc"])
        trusted = bool(row["trusted_fingerprint"])

        machines.append(
            {
                "id": mid,
                "name": name,
                "alias": row["alias"] or "",
                "port": port,
                "online": online,
                "connectable": online and port > 0,
                "platform": platform,
                "username": ssh_user,
                "sshUsername": ssh_user,
                "usernameSource": user_source,
                "hasSavedPassword": has_pwd,
                "trusted": trusted,
                "fingerprint": row["trusted_fingerprint"] or "",
                "trafficIn": tin,
                "trafficOut": tout,
                "whoami": ssh_user if user_source == "verified" else "",
                "whoamiStatus": "verified" if user_source == "verified" else ("cached" if ssh_user else ""),
            }
        )

    machines.sort(key=lambda m: (not m["online"], m["alias"] or m["name"]))
    return machines, online_cnt, total_in, total_out


async def find_machine(mid: str) -> Optional[dict]:
    machines, _, _, _ = await list_enriched_machines()
    for m in machines:
        if m["id"] == mid:
            return m
    return None


async def probe_ssh_fingerprint(port: int) -> str:
    key = await asyncio.wait_for(
        asyncssh.get_server_host_key("127.0.0.1", port),
        timeout=8,
    )
    return key.get_fingerprint("sha256")


# ================= 持久 SSH 终端管理 =================
class TerminalSession:
    def __init__(
        self,
        tid: str,
        machine: dict,
        username: str,
        cols: int,
        rows: int,
        request_id: str,
    ):
        self.id = tid
        self.machine_id = machine["id"]
        self.name = machine["alias"] or machine["name"]
        self.username = username
        self.platform = machine["platform"]
        self.port = machine["port"]
        self.cols = cols
        self.rows = rows
        self.request_id = request_id
        self.state = "connecting"
        self.message = ""
        self.conn: Optional[asyncssh.SSHClientConnection] = None
        self.proc: Optional[asyncssh.SSHClientProcess] = None
        self.seq = 0
        self.buffer: collections.deque = collections.deque(maxlen=MAX_RING_CHUNKS)
        self.subscribers: set = set()
        self._reader_task: Optional[asyncio.Task] = None

    def to_dict(self) -> dict:
        return {
            "id": self.id,
            "machineId": self.machine_id,
            "name": self.name,
            "username": self.username,
            "platform": self.platform,
            "port": self.port,
            "cols": self.cols,
            "rows": self.rows,
            "state": self.state,
            "message": self.message,
            "requestId": self.request_id,
        }

    async def start(self, password: str):
        self.conn = await asyncio.wait_for(
            asyncssh.connect(
                "127.0.0.1",
                port=self.port,
                username=self.username,
                password=password,
                known_hosts=None,
                keepalive_interval=20,
                keepalive_count_max=3,
            ),
            timeout=15,
        )
        self.proc = await self.conn.create_process(
            term_type="xterm-256color",
            term_size=(self.cols, self.rows),
            encoding=None,
        )
        self.state = "connected"
        self._reader_task = asyncio.create_task(self._read_loop())

    async def _read_loop(self):
        try:
            while self.proc and not self.proc.stdout.at_eof():
                chunk = await self.proc.stdout.read(4096)
                if not chunk:
                    break
                b64_data = base64.b64encode(chunk).decode("ascii")
                self.seq += 1
                item = (self.seq, b64_data)
                self.buffer.append(item)
                await self._broadcast({"type": "output", "seq": self.seq, "data": b64_data})
        except asyncio.CancelledError:
            return
        except Exception as e:
            self.message = f"SSH 连接中断: {e}"
        finally:
            self.state = "ended"
            if not self.message:
                self.message = "远端 SSH 已断开"
            await self._broadcast({"type": "ended", "message": self.message})
            if self.conn:
                try:
                    self.conn.close()
                except Exception:
                    pass

    async def _broadcast(self, payload: dict):
        dead = []
        raw = json.dumps(payload, ensure_ascii=False)
        for ws in list(self.subscribers):
            try:
                await ws.send_str(raw)
            except Exception:
                dead.append(ws)
        for ws in dead:
            self.subscribers.discard(ws)

    async def write_input(self, data: str):
        if self.proc and self.state == "connected":
            self.proc.stdin.write(data.encode("utf-8"))

    async def resize(self, cols: int, rows: int):
        if cols > 0 and rows > 0:
            self.cols = cols
            self.rows = rows
            if self.proc and self.state == "connected":
                try:
                    self.proc.change_terminal_size(cols, rows)
                except Exception:
                    pass

    async def close(self):
        self.state = "ended"
        self.message = "已手动断开"
        if self._reader_task:
            self._reader_task.cancel()
        if self.proc:
            try:
                self.proc.terminate()
            except Exception:
                pass
        if self.conn:
            try:
                self.conn.close()
            except Exception:
                pass
        await self._broadcast({"type": "ended", "message": self.message})


TERMINALS: Dict[str, TerminalSession] = {}
TICKETS: Dict[str, Tuple[str, str, float]] = {}  # stream ticket -> (terminal_id, sid, expires_at)
PREPARE_TICKETS: Dict[str, Tuple[dict, str, float]] = {}  # prepare ticket -> (payload, sid, expires_at)


def issue_ticket(terminal_id: str, sid: str) -> str:
    now = time.time()
    for k in [k for k, v in TICKETS.items() if v[2] < now]:
        TICKETS.pop(k, None)
    ticket = secrets.token_urlsafe(36)  # 48 chars [A-Za-z0-9_-]
    TICKETS[ticket] = (terminal_id, sid, now + TICKET_TTL)
    return ticket


def issue_prepare_ticket(payload: dict, sid: str) -> str:
    now = time.time()
    for k in [k for k, v in PREPARE_TICKETS.items() if v[2] < now]:
        PREPARE_TICKETS.pop(k, None)
    ticket = secrets.token_urlsafe(36)
    PREPARE_TICKETS[ticket] = (payload, sid, now + TICKET_TTL)
    return ticket


# ================= 鉴权辅助 =================
def get_session(request: web.Request) -> Optional[sqlite3.Row]:
    sid = request.cookies.get(SESSION_COOKIE, "")
    if not sid:
        return None
    row = DB.execute("SELECT * FROM sessions WHERE sid = ?", (sid,)).fetchone()
    if not row:
        return None
    if row["expires_at"] < time.time():
        DB.execute("DELETE FROM sessions WHERE sid = ?", (sid,))
        DB.commit()
        return None
    return row


def require_auth(request: web.Request, check_csrf: bool = False) -> sqlite3.Row:
    sess = get_session(request)
    if not sess:
        raise web.HTTPUnauthorized(
            text=json.dumps({"error": "登录已过期，请重新登录。"}, ensure_ascii=False),
            content_type="application/json",
        )
    if check_csrf:
        hdr = request.headers.get("X-FRP-CSRF", "")
        if hdr and not hmac.compare_digest(hdr, sess["csrf"]):
            raise web.HTTPForbidden(
                text=json.dumps({"error": "CSRF 校验失败，请重试。"}, ensure_ascii=False),
                content_type="application/json",
            )
    return sess


async def read_json_body(request: web.Request) -> dict:
    try:
        return await request.json()
    except Exception:
        return {}


# ================= HTTP 接口 =================
async def handle_login(request: web.Request) -> web.Response:
    body = await read_json_body(request)
    username = str(body.get("username", "")).strip()
    password = str(body.get("password", ""))
    expected_pwd = get_dash_pwd()
    if not (hmac.compare_digest(username, DASH_USER) and hmac.compare_digest(password, expected_pwd)):
        return web.json_response({"error": "用户名或密码错误。"}, status=401)

    sid = secrets.token_urlsafe(36)  # 48 chars [A-Za-z0-9_-]
    csrf = secrets.token_hex(16)
    now = time.time()
    DB.execute(
        "INSERT INTO sessions (sid, username, csrf, created_at, expires_at) VALUES (?, ?, ?, ?, ?)",
        (sid, username, csrf, now, now + SESSION_TTL),
    )
    DB.commit()

    resp = web.json_response({"ok": True, "username": username, "csrf": csrf})
    resp.set_cookie(
        SESSION_COOKIE,
        sid,
        max_age=SESSION_TTL,
        path="/",
        httponly=True,
        secure=True,
        samesite="Lax",
    )
    return resp


async def handle_logout(request: web.Request) -> web.Response:
    sess = get_session(request)
    if sess:
        DB.execute("DELETE FROM sessions WHERE sid = ?", (sess["sid"],))
        DB.commit()
    resp = web.json_response({"ok": True})
    resp.del_cookie(SESSION_COOKIE, path="/")
    return resp


async def handle_me(request: web.Request) -> web.Response:
    sess = require_auth(request)
    return web.json_response({"ok": True, "username": sess["username"], "csrf": sess["csrf"]})


async def handle_machines(request: web.Request) -> web.Response:
    require_auth(request)
    machines, online_cnt, total_in, total_out = await list_enriched_machines()
    return web.json_response(
        {
            "machines": machines,
            "online": online_cnt,
            "totalIn": total_in,
            "totalOut": total_out,
        }
    )


async def handle_machine_prepare(request: web.Request) -> web.Response:
    sess = require_auth(request, check_csrf=True)
    mid = request.match_info["id"]
    m = await find_machine(mid)
    if not m:
        return web.json_response({"error": "未找到该机器。"}, status=404)
    if not m["connectable"]:
        return web.json_response({"error": "机器当前离线，无法连接。"}, status=400)

    try:
        live_fp = await probe_ssh_fingerprint(m["port"])
    except Exception as e:
        return web.json_response({"error": f"无法探测 SSH 主机指纹: {e}"}, status=502)

    body = await read_json_body(request)
    row = get_machine_row(mid)
    saved_fp = row["trusted_fingerprint"] if row else ""
    trusted = bool(saved_fp and saved_fp == live_fp)
    has_saved_pwd = bool(row and row["ssh_password_enc"] and trusted)

    prep_payload = {
        "machineId": mid,
        "username": str(body.get("username") or "").strip(),
        "password": str(body.get("password") or ""),
        "remember": bool(body.get("remember")),
        "trust": bool(body.get("trust")),
        "useSaved": bool(body.get("useSaved")),
        "fingerprint": live_fp,
    }
    prep_ticket = issue_prepare_ticket(prep_payload, sess["sid"])

    return web.json_response(
        {
            "id": mid,
            "machineId": mid,
            "name": m["alias"] or m["name"],
            "alias": m["alias"],
            "port": m["port"],
            "platform": m["platform"],
            "fingerprint": live_fp,
            "trusted": trusted,
            "hasSavedPassword": has_saved_pwd,
            "username": m["username"],
            "usernameSource": m["usernameSource"],
            "ticket": prep_ticket,
        }
    )


async def handle_machine_profile(request: web.Request) -> web.Response:
    require_auth(request, check_csrf=True)
    mid = request.match_info["id"]
    m = await find_machine(mid)
    row = get_machine_row(mid)
    if not m and not row:
        return web.json_response({"error": "未找到该机器。"}, status=404)

    proxy_name = m["name"] if m else row["proxy_name"]
    body = await read_json_body(request)
    updates = {}
    if "alias" in body:
        updates["alias"] = str(body.get("alias") or "").strip()[:64]
    if body.get("forgetPassword"):
        updates["ssh_password_enc"] = ""
    if body.get("resetTrust"):
        updates["trusted_fingerprint"] = ""
        updates["ssh_password_enc"] = ""
    if updates:
        upsert_machine_row(mid, proxy_name, **updates)

    row = get_machine_row(mid)
    return web.json_response(
        {
            "ok": True,
            "id": mid,
            "alias": row["alias"] if row else "",
            "trusted": bool(row and row["trusted_fingerprint"]),
            "hasSavedPassword": bool(row and row["ssh_password_enc"]),
        }
    )


async def handle_machine_credentials(request: web.Request) -> web.Response:
    require_auth(request)
    mid = request.match_info["id"]
    m = await find_machine(mid)
    row = get_machine_row(mid)
    if not m and not row:
        return web.json_response({"error": "未找到该机器。"}, status=404)

    port = m["port"] if m else 0
    username = (m["username"] if m else (row["ssh_username"] if row else "")) or "root"
    pwd = decrypt_text(row["ssh_password_enc"]) if row else ""
    has_pwd = bool(pwd)
    ssh_cmd = f"ssh -J root@{FRP_DOMAIN} -p {port} {username}@127.0.0.1" if port else ""

    return web.json_response(
        {
            "host": FRP_DOMAIN,
            "port": port,
            "username": username,
            "hasPassword": has_pwd,
            "password": pwd if has_pwd else "",
            "sshCommand": ssh_cmd,
            "powershellCommand": ssh_cmd,
        }
    )


async def handle_terminals_list(request: web.Request) -> web.Response:
    require_auth(request)
    items = [t.to_dict() for t in TERMINALS.values() if t.state != "ended"]
    return web.json_response({"terminals": items})


async def handle_terminals_open(request: web.Request) -> web.Response:
    sess = require_auth(request, check_csrf=True)
    body = await read_json_body(request)

    prep_ticket = str(body.get("ticket") or "").strip()
    prep = {}
    if prep_ticket:
        info = PREPARE_TICKETS.pop(prep_ticket, None)
        if info and info[2] >= time.time():
            prep = info[0]

    mid = str(body.get("machineId") or body.get("id") or prep.get("machineId") or "").strip()
    m = await find_machine(mid)
    if not m:
        return web.json_response({"error": "未找到该机器。"}, status=404)
    if not m["connectable"]:
        return web.json_response({"error": "机器当前离线，无法连接。"}, status=400)

    row = get_machine_row(mid)
    use_saved = bool(body.get("useSaved") or prep.get("useSaved"))
    username = str(body.get("username") or prep.get("username") or "").strip()
    password = str(body.get("password") or prep.get("password") or "")
    remember = bool(body.get("remember") or prep.get("remember"))
    trust = bool(body.get("trust") or prep.get("trust"))
    fingerprint = str(body.get("fingerprint") or prep.get("fingerprint") or "").strip()
    cols = int(body.get("cols") or 80)
    rows = int(body.get("rows") or 24)
    request_id = str(body.get("requestId") or "")

    if (use_saved or not password) and row:
        if not username:
            username = row["ssh_username"]
        if not password and row["ssh_password_enc"]:
            password = decrypt_text(row["ssh_password_enc"])

    if not username or not password:
        return web.json_response({"error": "请输入 SSH 用户名和密码。"}, status=400)

    tid = secrets.token_hex(16)  # 32 hex
    term = TerminalSession(tid, m, username, cols, rows, request_id)
    try:
        await term.start(password)
    except asyncssh.PermissionDenied:
        return web.json_response({"error": "SSH 用户名或密码错误。"}, status=401)
    except Exception as e:
        return web.json_response({"error": f"SSH 连接失败: {e}"}, status=502)

    TERMINALS[tid] = term

    updates = {"ssh_username": username, "username_source": "verified"}
    if trust and fingerprint:
        updates["trusted_fingerprint"] = fingerprint
    if remember:
        updates["ssh_password_enc"] = encrypt_text(password)
    upsert_machine_row(mid, m["name"], **updates)

    ticket = issue_ticket(tid, sess["sid"])
    data = term.to_dict()
    data["ticket"] = ticket
    return web.json_response(data)


async def handle_terminal_attach(request: web.Request) -> web.Response:
    sess = require_auth(request, check_csrf=True)
    tid = request.match_info["id"]
    term = TERMINALS.get(tid)
    if not term or term.state == "ended":
        return web.json_response({"error": "远端会话已结束，请返回列表重新连接。"}, status=404)
    ticket = issue_ticket(tid, sess["sid"])
    data = term.to_dict()
    data["ticket"] = ticket
    return web.json_response(data)


async def handle_terminal_disconnect(request: web.Request) -> web.Response:
    require_auth(request, check_csrf=True)
    tid = request.match_info["id"]
    term = TERMINALS.pop(tid, None)
    if term:
        await term.close()
    return web.json_response({"ok": True, "state": "ended"})


async def handle_agent_machines(request: web.Request) -> web.Response:
    require_auth(request)
    machines, online_cnt, _, _ = await list_enriched_machines()
    return web.json_response({"machines": machines, "online": online_cnt})


async def handle_agent_machine_refresh(request: web.Request) -> web.Response:
    require_auth(request)
    machines, online_cnt, _, _ = await list_enriched_machines()
    return web.json_response({"machines": machines, "online": online_cnt})


async def handle_latest_json(request: web.Request) -> web.Response:
    return web.json_response(
        {
            "channel": "stable",
            "versionCode": 10705,
            "versionName": "1.7.5",
            "minSdk": 26,
            "size": 0,
            "sha256": "0" * 64,
            "apkUrl": f"https://{FRP_DOMAIN}/app/frp/frp-console-1.7.5.apk",
            "notes": "当前已是最新版本 1.7.5。",
        }
    )


# ================= WebSocket 终端流 =================
def extract_ticket_from_ws(request: web.Request) -> str:
    proto_hdr = request.headers.get("Sec-WebSocket-Protocol", "")
    for part in proto_hdr.split(","):
        p = part.strip()
        if p.startswith("ticket."):
            return p[len("ticket."):]
    return request.query.get("ticket", "")


async def handle_console_stream(request: web.Request) -> web.WebSocketResponse:
    ticket = extract_ticket_from_ws(request)
    info = TICKETS.pop(ticket, None)
    ws = web.WebSocketResponse(protocols=("frp193",), heartbeat=25)
    await ws.prepare(request)

    if not info or info[2] < time.time():
        await ws.send_str(json.dumps({"type": "ended", "message": "连接凭证无效或已过期。"}, ensure_ascii=False))
        await ws.close()
        return ws

    tid = info[0]
    term = TERMINALS.get(tid)
    if not term or term.state == "ended":
        await ws.send_str(json.dumps({"type": "ended", "message": "远端 SSH 会话已结束。"}, ensure_ascii=False))
        await ws.close()
        return ws

    term.subscribers.add(ws)
    resumed = False
    try:
        async for msg in ws:
            if msg.type != aiohttp.WSMsgType.TEXT:
                continue
            try:
                ev = json.loads(msg.data)
            except Exception:
                continue
            etype = ev.get("type")
            if etype == "resume":
                after = int(ev.get("after") or 0)
                replay_items = [(s, d) for (s, d) in list(term.buffer) if s > after]
                replaying = len(replay_items) > 0
                reset = after > 0 and len(term.buffer) > 0 and term.buffer[0][0] > after + 1
                await ws.send_str(json.dumps({"type": "ready", "replaying": replaying, "reset": reset}))
                for s, d in replay_items:
                    await ws.send_str(json.dumps({"type": "output", "seq": s, "data": d}, ensure_ascii=False))
                await ws.send_str(json.dumps({"type": "caughtUp"}))
                resumed = True
            elif etype == "input":
                data = ev.get("data", "")
                if isinstance(data, str) and data:
                    await term.write_input(data)
            elif etype == "resize":
                cols = int(ev.get("cols") or 0)
                rows = int(ev.get("rows") or 0)
                await term.resize(cols, rows)
    finally:
        term.subscribers.discard(ws)

    return ws


def create_app() -> web.Application:
    app = web.Application()
    app.router.add_post("/console/api/login", handle_login)
    app.router.add_post("/console/api/logout", handle_logout)
    app.router.add_get("/console/api/me", handle_me)
    app.router.add_get("/console/api/machines", handle_machines)
    app.router.add_post(r"/console/api/machines/{id:[a-f0-9]{24}}/prepare", handle_machine_prepare)
    app.router.add_post(r"/console/api/machines/{id:[a-f0-9]{24}}/profile", handle_machine_profile)
    app.router.add_get(r"/console/api/machines/{id:[a-f0-9]{24}}/credentials", handle_machine_credentials)
    app.router.add_post(r"/console/api/machines/{id:[a-f0-9]{24}}/credentials", handle_machine_credentials)
    app.router.add_get("/console/api/terminals", handle_terminals_list)
    app.router.add_post("/console/api/terminals/open", handle_terminals_open)
    app.router.add_post(r"/console/api/terminals/{id:[a-f0-9]{32}}/attach", handle_terminal_attach)
    app.router.add_post(r"/console/api/terminals/{id:[a-f0-9]{32}}/disconnect", handle_terminal_disconnect)
    app.router.add_get("/console/api/agent/machines", handle_agent_machines)
    app.router.add_post("/console/api/agent/machines/refresh", handle_agent_machine_refresh)
    app.router.add_post(r"/console/api/agent/machines/{id:[a-f0-9]{24}}/refresh", handle_agent_machine_refresh)
    app.router.add_get("/console/stream", handle_console_stream)
    app.router.add_get("/console/ws", handle_console_stream)
    app.router.add_get("/app/frp/latest.json", handle_latest_json)
    return app


if __name__ == "__main__":
    web.run_app(create_app(), host=LISTEN_HOST, port=LISTEN_PORT, print=lambda s: print(s, flush=True))
