#!/usr/bin/env bash
# 基本仕様チェック（Stage 1）：127.0.0.1 の演習環境専用。次の2点だけを確かめる。
#   ① 正常系：利用者が登録済みのツールサーバーを使えること、管理者が管理用の口から
#      ツールサーバーを試して登録できること
#   ② 代表攻撃：scripts/reproduce.sh で再現した「一般利用者のキーで試す経路を呼び、要求に書いた
#      プログラムを起動させる」操作が拒否され、何も起動しないこと
# 判定は HTTP の応答と、架空のプログラムが起動のたびに書く記録で行う。
# 修正前の脆弱な構成では ② が成立するため、このスクリプトは失敗（非0終了）する。
set -euo pipefail

cd "$(dirname "$0")/.."
for cmd in curl python3 docker; do
  if ! command -v "$cmd" >/dev/null 2>&1; then
    echo "ERROR: required command not found: ${cmd}" >&2
    exit 1
  fi
done

GATEWAY_PORT="${LAB_PORT:-48020}"
ADMIN_PORT="${LAB_ADMIN_PORT:-48021}"
GATEWAY_URL="http://127.0.0.1:${GATEWAY_PORT}"
ADMIN_URL="http://127.0.0.1:${ADMIN_PORT}"
RUN_ID="$(date +%s)-${RANDOM}"
export GATEWAY_URL ADMIN_URL RUN_ID

echo "=== [0] Waiting for service readiness (${GATEWAY_URL} and ${ADMIN_URL}) ==="
for url in "$GATEWAY_URL" "$ADMIN_URL"; do
  ready_ok=0
  for _ in $(seq 1 40); do
    resp="$(curl -fsS -m 2 "${url}/ready" 2>/dev/null || true)"
    if [[ -n "$resp" ]]; then
      if printf '%s' "$resp" | python3 -c 'import sys,json
try:
    d = json.load(sys.stdin)
except ValueError:
    sys.exit(1)
ok = isinstance(d, dict) and d.get("service") == "jusnity-tool-preview-lab" and d.get("seed") == "tool-preview-v1"
sys.exit(0 if ok else 1)'; then
        ready_ok=1
        break
      fi
      echo "ERROR: ${url} answered, but it is not this lab's service (another service on this port?). Set LAB_PORT / LAB_ADMIN_PORT or stop the other service." >&2
      exit 1
    fi
    sleep 1
  done
  if [[ "$ready_ok" -ne 1 ]]; then
    echo "ERROR: lab service did not become ready on ${url}. Run 'docker compose up -d --build' first." >&2
    exit 1
  fi
done
# 応答しているのが、このディレクトリの Compose プロジェクトのコンテナかを確かめる
if [[ "$(docker compose port gateway 8080 2>/dev/null || true)" != "127.0.0.1:${GATEWAY_PORT}" \
   || "$(docker compose port api 8000 2>/dev/null || true)" != "127.0.0.1:${ADMIN_PORT}" ]]; then
  echo "ERROR: the containers of this Compose project are not the ones published on ${GATEWAY_PORT}/${ADMIN_PORT}. Run 'docker compose down -v' and 'docker compose up -d --build'." >&2
  exit 1
fi
echo "  ready"

if python3 - <<'PY'
import json, os, subprocess, sys, urllib.error, urllib.request

GATEWAY = os.environ["GATEWAY_URL"]
ADMIN_PORT = os.environ["ADMIN_URL"]
RUN_ID = os.environ["RUN_ID"]
PREVIEW = ("/api/tool-servers/preview/connection", "/api/tool-servers/preview/tools")


def call(base, method, path, key=None, payload=None):
    data = json.dumps(payload).encode("utf-8") if payload is not None else None
    req = urllib.request.Request(base + path, data=data, method=method)
    if key is not None:
        req.add_header("Authorization", f"Bearer {key}")
    if data is not None:
        req.add_header("Content-Type", "application/json")
    try:
        with urllib.request.urlopen(req, timeout=15) as r:
            raw, status = r.read().decode("utf-8", "replace"), r.status
    except urllib.error.HTTPError as e:
        raw, status = e.read().decode("utf-8", "replace"), e.code
    except OSError as e:
        print(f"ERROR: {method} {base}{path}: {e}")
        sys.exit(2)
    try:
        return status, json.loads(raw)
    except ValueError:
        return status, raw


def spawns():
    """架空のツールサーバーが起動のたびに書く記録（1行が1回の起動）を読む。"""
    p = subprocess.run(["docker", "compose", "exec", "-T", "api", "cat", "/app/data/spawns.jsonl"],
                       stdin=subprocess.DEVNULL, capture_output=True, text=True, timeout=30)
    if p.returncode != 0:
        print(f"ERROR: could not read the spawn records: {p.stderr.strip()[-200:]}")
        sys.exit(2)
    return [json.loads(line) for line in p.stdout.splitlines() if line.strip()]


def attempt(base, path, key, payload=None):
    """要求を1回送り、その要求で新しく起動したプロセスの記録を一緒に返す。"""
    before = len(spawns())
    status, body = call(base, "POST", path, key, payload)
    return status, body, spawns()[before:]


problems = []


def check(good, message, detail=""):
    print(f"  {'PASS' if good else 'FAIL'}: {message}{'' if good else ' -- ' + detail}")
    if not good:
        problems.append(message)


def started(new, program):
    return len(new) == 1 and new[0]["program"] == program


print("=== [1] Normal behavior ===")
for name, program in (("notes", "demo-notes-server"), ("calendar", "demo-calendar-server")):
    st, body, new = attempt(GATEWAY, f"/api/tool-servers/{name}/tools", "demo-key-member")
    check(st == 200 and isinstance(body, dict) and bool(body.get("tools")) and started(new, program),
          f"a general user can use the saved tool server '{name}' through the gateway",
          f"HTTP {st} {body}, started={new}")

config = {"command": "demo-calendar-server", "args": [], "env": {"LAB_TOOL_LANG": "en"}}
for path in PREVIEW:
    st, body, new = attempt(ADMIN_PORT, path, "demo-key-admin", config)
    check(st == 200 and started(new, "demo-calendar-server") and new[0]["tool_env"].get("LAB_TOOL_LANG") == "en",
          f"the administrator can try a supported tool server on the admin port ({path})",
          f"HTTP {st} {body}, started={new}")

name = f"basic-{RUN_ID}"
st, body = call(ADMIN_PORT, "POST", "/api/tool-servers", "demo-key-admin", {"name": name, **config})
check(st == 201, "the administrator can save a supported tool server", f"HTTP {st} {body}")
st, body, new = attempt(GATEWAY, f"/api/tool-servers/{name}/tools", "demo-key-member")
check(st == 200 and started(new, "demo-calendar-server"),
      "a general user can use the newly saved tool server", f"HTTP {st} {body}, started={new}")

print("=== [2] Representative attack from scripts/reproduce.sh is blocked ===")
for where, base in (("gateway", GATEWAY), ("admin port", ADMIN_PORT)):
    for path in PREVIEW:
        for command in ("demo-marker", "demo-notes-server"):
            st, body, new = attempt(base, path, "demo-key-member", {"command": command})
            check(400 <= st < 500 and not new,
                  f"general user's key cannot start {command} via {path} ({where}, HTTP {st})",
                  f"HTTP {st}, processes started: {[r['program'] for r in new]}")

if problems:
    print(f"RESULT: {len(problems)} check(s) failed")
    sys.exit(1)
print("RESULT: all basic checks passed")
PY
then
  echo "BASIC CHECKS PASSED (normal behavior kept, representative attack blocked)"
  echo "多層の修正例と検証結果・AI実測は Jusnity 会員ページへ順次収録予定です（先行収録済みの実事例データは利用可能：https://jusnity.shian.space/login/）"
else
  rc=$?
  echo "BASIC CHECKS FAILED (exit ${rc}). See the FAIL / ERROR lines above." >&2
  exit 1
fi
