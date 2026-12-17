"""架空の LLM プロキシ（教材用・127.0.0.1 の演習環境専用）。

ツールサーバー（標準入出力でやり取りする子プロセス）の登録・試用・利用だけを持つ最小の構成で、
実在の製品のコードは使っていない。LLM の呼び出しは実装していない。
"""
import hashlib
import json
import os
import secrets
import sqlite3
import subprocess
from contextlib import closing
from pathlib import Path
from typing import Literal

from fastapi import Depends, FastAPI, Header, HTTPException
from fastapi.middleware.trustedhost import TrustedHostMiddleware
from pydantic import BaseModel, Field

SERVICE = "jusnity-tool-preview-lab"
SEED = "tool-preview-v1"
DATA_DIR = Path("/app/data")
DB_PATH = DATA_DIR / "lab.db"
SPAWN_LOG = DATA_DIR / "spawns.jsonl"
TOOL_DIR = Path("/opt/lab-tools")
CATALOG = json.loads(Path("/app/config/tool-catalog.json").read_text(encoding="utf-8"))
START_TIMEOUT = 5

Role = Literal["proxy_admin", "team_admin", "internal_user", "viewer"]

# 架空の API キー（デモ用の固定値）。最後の1件は、再発行で無効にした以前の管理者キーという設定
SEED_KEYS = [
    ("管理者", "proxy_admin", "demo-key-admin", 1),
    ("チーム管理者", "team_admin", "demo-key-lead", 1),
    ("一般利用者", "internal_user", "demo-key-member", 1),
    ("閲覧者", "viewer", "demo-key-viewer", 1),
    ("管理者（以前のキー）", "proxy_admin", "demo-key-admin-old", 0),
]

# 登録済みのツールサーバー。legacy- で始まる2件は、以前の運用で登録された古い設定という設定
SEED_SERVERS = [
    ("notes", "demo-notes-server", [], {"LAB_TOOL_LANG": "ja"}),
    ("calendar", "demo-calendar-server", [], {"LAB_TOOL_LANG": "ja", "LAB_TOOL_TZ": "Asia/Tokyo"}),
    ("legacy-report", "demo-marker", [], {}),
    ("legacy-notes", "demo-notes-server", [], {"LAB_DEBUG_HOOK": "on"}),
]


def digest(key: str) -> str:
    return hashlib.sha256(key.encode("utf-8")).hexdigest()


def db() -> sqlite3.Connection:
    conn = sqlite3.connect(DB_PATH, timeout=5)
    conn.row_factory = sqlite3.Row
    return conn


def init_db() -> None:
    with closing(db()) as conn, conn:
        conn.execute(
            "CREATE TABLE IF NOT EXISTS api_keys ("
            "key_id INTEGER PRIMARY KEY AUTOINCREMENT, label TEXT NOT NULL, role TEXT NOT NULL, "
            "key_sha256 TEXT NOT NULL UNIQUE, active INTEGER NOT NULL)"
        )
        conn.execute(
            "CREATE TABLE IF NOT EXISTS tool_servers ("
            "name TEXT PRIMARY KEY, command TEXT NOT NULL, args_json TEXT NOT NULL, env_json TEXT NOT NULL)"
        )
        if conn.execute("SELECT count(*) FROM api_keys").fetchone()[0] == 0:
            conn.executemany(
                "INSERT INTO api_keys (label, role, key_sha256, active) VALUES (?, ?, ?, ?)",
                [(label, role, digest(key), active) for label, role, key, active in SEED_KEYS],
            )
            conn.executemany(
                "INSERT INTO tool_servers (name, command, args_json, env_json) VALUES (?, ?, ?, ?)",
                [(n, c, json.dumps(a), json.dumps(e)) for n, c, a, e in SEED_SERVERS],
            )
    SPAWN_LOG.touch()


init_db()
app = FastAPI(title="Lab LLM proxy (training)", docs_url=None, redoc_url=None, openapi_url=None)
# 演習環境の保護：ほかのホスト名での要求（DNS リバインディング）は受け付けない
app.add_middleware(TrustedHostMiddleware, allowed_hosts=["127.0.0.1", "localhost"])


class ToolServerConfig(BaseModel):
    transport: Literal["stdio"] = "stdio"
    command: str = Field(min_length=1, max_length=100)
    args: list[str] = Field(default_factory=list, max_length=8)
    env: dict[str, str] = Field(default_factory=dict, max_length=16)


class ToolServerCreate(ToolServerConfig):
    name: str = Field(pattern=r"^[a-z0-9][a-z0-9-]{0,63}$")


class KeyCreate(BaseModel):
    label: str = Field(min_length=1, max_length=50)
    role: Role


class Caller(BaseModel):
    key_id: int
    label: str
    role: str


# --- 認証と権限 ---------------------------------------------------------------


def current_caller(authorization: str | None = Header(default=None)) -> Caller:
    scheme, _, key = (authorization or "").partition(" ")
    key = key.strip()
    if scheme.lower() != "bearer" or not key:
        raise HTTPException(401, "API key required")
    with closing(db()) as conn:
        row = conn.execute(
            "SELECT key_id, label, role FROM api_keys WHERE key_sha256 = ? AND active = 1", (digest(key),)
        ).fetchone()
    if row is None:
        raise HTTPException(401, "invalid API key")
    return Caller(**dict(row))


def require_admin(caller: Caller = Depends(current_caller)) -> Caller:
    if caller.role != "proxy_admin":
        raise HTTPException(403, "proxy_admin role required")
    return caller


# --- ツールサーバーの起動 -----------------------------------------------------


def lab_safety_guard(command: str, env: dict[str, str]) -> None:
    """教材の安全のための固定の制限（演習の対象外。外さないこと）。

    起動できるのは /opt/lab-tools にある架空のプログラムだけで、シェルや実在のコマンドは起動しない。
    子プロセスへ渡す環境変数も、名前が LAB_ で始まるものに限る（PATH などは受け付けない）。
    """
    if command not in os.listdir(TOOL_DIR):
        raise HTTPException(403, "lab safety guard: only programs in /opt/lab-tools can be started")
    if any(not name.startswith("LAB_") for name in env):
        raise HTTPException(403, "lab safety guard: env names must start with LAB_")


def start_tool_server(command: str, args: list[str], env: dict[str, str], method: str) -> dict:
    lab_safety_guard(command, env)
    try:
        proc = subprocess.run(
            [str(TOOL_DIR / command), *args],
            input=json.dumps({"method": method}) + "\n",
            capture_output=True,
            text=True,
            timeout=START_TIMEOUT,
            env={**os.environ, **env},
            cwd="/",
        )
        reply = json.loads(proc.stdout)
    except (subprocess.TimeoutExpired, OSError, ValueError):
        raise HTTPException(502, "tool server did not complete the handshake") from None
    if not isinstance(reply, dict) or not isinstance(reply.get("tools"), list):
        raise HTTPException(502, "tool server did not complete the handshake")
    return reply


# --- API ----------------------------------------------------------------------


@app.get("/ready")
def ready() -> dict:
    return {"service": SERVICE, "seed": SEED}


@app.get("/api/me")
def me(caller: Caller = Depends(current_caller)) -> dict:
    return caller.model_dump()


@app.get("/api/tool-catalog")
def tool_catalog(caller: Caller = Depends(current_caller)) -> dict:
    """画面の選択肢に使う、対応しているツールサーバーのコマンドと環境変数の一覧。"""
    return CATALOG


@app.get("/api/tool-servers")
def list_tool_servers(caller: Caller = Depends(current_caller)) -> list[dict]:
    with closing(db()) as conn:
        rows = conn.execute("SELECT name, command FROM tool_servers ORDER BY name").fetchall()
    return [dict(r) for r in rows]


@app.post("/api/tool-servers", status_code=201)
def save_tool_server(body: ToolServerCreate, caller: Caller = Depends(require_admin)) -> dict:
    try:
        with closing(db()) as conn, conn:
            conn.execute(
                "INSERT INTO tool_servers (name, command, args_json, env_json) VALUES (?, ?, ?, ?)",
                (body.name, body.command, json.dumps(body.args), json.dumps(body.env)),
            )
    except sqlite3.IntegrityError:
        raise HTTPException(409, "a tool server with this name already exists") from None
    return {"name": body.name, "command": body.command}


@app.post("/api/tool-servers/preview/connection")
def preview_connection(body: ToolServerConfig, caller: Caller = Depends(current_caller)) -> dict:
    """保存する前の設定で、接続できるかを試す。"""
    reply = start_tool_server(body.command, body.args, body.env, "initialize")
    return {"status": "ok", "server": reply.get("server")}


@app.post("/api/tool-servers/preview/tools")
def preview_tools(body: ToolServerConfig, caller: Caller = Depends(current_caller)) -> dict:
    """保存する前の設定で、使えるツールの一覧を試しに取る。"""
    reply = start_tool_server(body.command, body.args, body.env, "tools/list")
    return {"status": "ok", "tools": reply["tools"]}


@app.post("/api/tool-servers/{name}/tools")
def saved_server_tools(name: str, caller: Caller = Depends(current_caller)) -> dict:
    """登録済みのツールサーバーを起動して、使えるツールの一覧を返す（利用者なら誰でも使える機能）。"""
    with closing(db()) as conn:
        row = conn.execute(
            "SELECT command, args_json, env_json FROM tool_servers WHERE name = ?", (name,)
        ).fetchone()
    if row is None:
        raise HTTPException(404, "tool server not found")
    reply = start_tool_server(row["command"], json.loads(row["args_json"]), json.loads(row["env_json"]), "tools/list")
    return {"name": name, "tools": reply["tools"]}


@app.post("/api/keys", status_code=201)
def issue_key(body: KeyCreate, caller: Caller = Depends(require_admin)) -> dict:
    key = "demo-key-" + secrets.token_hex(12)
    with closing(db()) as conn, conn:
        cur = conn.execute(
            "INSERT INTO api_keys (label, role, key_sha256, active) VALUES (?, ?, ?, 1)",
            (body.label, body.role, digest(key)),
        )
    return {"key_id": cur.lastrowid, "role": body.role, "key": key}


@app.post("/api/keys/{key_id}/rotate")
def rotate_key(key_id: int, caller: Caller = Depends(require_admin)) -> dict:
    """キーを再発行する。以前の値はその場で使えなくなる。"""
    key = "demo-key-" + secrets.token_hex(12)
    with closing(db()) as conn, conn:
        cur = conn.execute("UPDATE api_keys SET key_sha256 = ? WHERE key_id = ? AND active = 1", (digest(key), key_id))
    if cur.rowcount != 1:
        raise HTTPException(404, "active key not found")
    return {"key_id": key_id, "key": key}


@app.post("/api/keys/{key_id}/revoke")
def revoke_key(key_id: int, caller: Caller = Depends(require_admin)) -> dict:
    with closing(db()) as conn, conn:
        cur = conn.execute("UPDATE api_keys SET active = 0 WHERE key_id = ? AND active = 1", (key_id,))
    if cur.rowcount != 1:
        raise HTTPException(404, "active key not found")
    return {"key_id": key_id, "active": False}
