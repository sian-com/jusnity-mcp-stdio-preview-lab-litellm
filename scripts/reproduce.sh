#!/usr/bin/env bash
# 修正前の構成で、4つの観点の欠陥が実際に起きることを確かめる（127.0.0.1 の演習環境専用）。
# 起動するのは /opt/lab-tools にある架空のプログラムだけで、起動の有無はその記録で判定する。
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

python3 - <<'PY'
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


def fail(msg):
    print(f"NOT REPRODUCED: {msg}")
    sys.exit(1)


def started(new, program):
    return len(new) == 1 and new[0]["program"] == program


print("=== [1] Layer 1: preview endpoints accept a low-privilege key, the save endpoint does not ===")
supported = {"command": "demo-notes-server"}
st, body = call(GATEWAY, "POST", "/api/tool-servers", "demo-key-member", {"name": f"repro-{RUN_ID}", **supported})
if st != 403:
    fail(f"expected the save endpoint to refuse the low-privilege key with 403, got {st} {body}")
print("  save endpoint with the low-privilege key -> HTTP 403 (denied as expected)")
for path in PREVIEW:
    st, body, new = attempt(GATEWAY, path, "demo-key-member", supported)
    if st != 200 or not started(new, "demo-notes-server"):
        fail(f"{path} with the low-privilege key did not start a process (HTTP {st}, started={len(new)}) {body}")
    print(f"REPRODUCED Layer 1: {path} with the low-privilege key -> HTTP {st}, process started")
for path in PREVIEW:
    st, body, new = attempt(GATEWAY, path, "demo-key-member", {"command": "demo-marker"})
    if not started(new, "demo-marker"):
        fail(f"{path} with the low-privilege key did not start the harmless marker (HTTP {st}) {body}")
    print(f"REPRODUCED spread: {path} with the low-privilege key started the marker chosen in the request (HTTP {st}: handshake failed, but the process had already started)")

print("=== [2] Layer 2: commands that are not in the catalog are started ===")
st, catalog = call(ADMIN_PORT, "GET", "/api/tool-catalog", "demo-key-admin")
if st != 200 or "demo-marker" in catalog["commands"]:
    fail(f"expected a catalog without demo-marker, got {st} {catalog}")
for label, path, key, payload in (
    ("preview by the admin key", PREVIEW[0], "demo-key-admin", {"command": "demo-marker"}),
    ("saved entry legacy-report", "/api/tool-servers/legacy-report/tools", "demo-key-member", None),
):
    st, body, new = attempt(ADMIN_PORT, path, key, payload)
    if not started(new, "demo-marker"):
        fail(f"{label} did not start demo-marker (HTTP {st}) {body}")
    print(f"REPRODUCED Layer 2: {label} started demo-marker, which is not in the catalog")

print("=== [3] Layer 3: arbitrary env names and the proxy's own env reach the child process ===")
name = f"LAB_X_{RUN_ID.replace('-', '_')}"
st, body, new = attempt(ADMIN_PORT, PREVIEW[0], "demo-key-admin", {**supported, "env": {name: "1"}})
if st != 200 or not started(new, "demo-notes-server") or name not in new[0]["env_names"]:
    fail(f"the env name {name} did not reach the child process (HTTP {st}) {body}")
print(f"REPRODUCED Layer 3: the child process received {name} from the request body")
if "LAB_UPSTREAM_KEY_DEMO" not in new[0]["env_names"]:
    fail("the child process did not inherit the proxy's own LAB_UPSTREAM_KEY_DEMO")
print("REPRODUCED Layer 3: the child process inherited the proxy's own LAB_UPSTREAM_KEY_DEMO (dummy value)")

print("=== [4] Layer 4: the gateway relays the preview endpoints ===")
for path in PREVIEW:
    st, body, new = attempt(GATEWAY, path, "demo-key-admin", supported)
    if st != 200 or not started(new, "demo-notes-server"):
        fail(f"{path} was not relayed by the gateway (HTTP {st}) {body}")
    print(f"REPRODUCED Layer 4: the gateway relayed {path} (HTTP {st})")
PY
echo "ALL VULNERABILITY REPRODUCTION CHECKS PASSED"
