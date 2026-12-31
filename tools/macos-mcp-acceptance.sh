#!/usr/bin/env bash
# Real-machine MCP acceptance (macOS + portable Linux CI).
# Usage: tools/macos-mcp-acceptance.sh [WORKDIR]
# Env: LEECH_BIN, BIG_ROOT (large read root for cache tests; default ~/Library/Caches on macOS,
#      or a built tree under WORKDIR on Linux), MCP_ACCEPT_PORT, GIT_ACCEPT_BASE (default origin/main).
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
BIN="${LEECH_BIN:-$ROOT/leech}"
BASE="${1:-$(mktemp -d)}"
export BASE
STATE_ROOT="$BASE/state-root"
READ_HOME="${READ_HOME:-${HOME:-$BASE/home}}"
mkdir -p "$STATE_ROOT" "$READ_HOME"

log() { echo "[accept] $*"; }
fail() { echo "[accept] FAIL: $*" >&2; exit 1; }
pass() { echo "[accept] PASS: $*"; }

cd "$ROOT"

log "check 1: blood test, blood build, lockfiles unchanged"
blood test
blood build -o "$ROOT/leech"
[[ -x "$ROOT/leech" ]] || fail "missing ./leech after build"
if ! git diff --quiet -- package.lock package.blood 2>/dev/null; then
  git diff -- package.lock package.blood | head -50
  fail "blood changed package.lock or package.blood (working tree dirty)"
fi
pass "build + tests + lockfiles"

# Big read root for cache / subpath tests
if [[ -n "${BIG_ROOT:-}" ]]; then
  BIG="$BIG_ROOT"
elif [[ "$(uname -s)" == "Darwin" ]] && [[ -d "${HOME}/Library/Caches" ]]; then
  BIG="${HOME}/Library/Caches"
else
  BIG="$BASE/big-read-root"
  rm -rf "$BIG"
  mkdir -p "$BIG/ccache/sub" "$BIG/Google"
  # Logical size >> default cache budget; few nodes so in-memory cache can hold the scan.
  python3 - <<'PY' "$BIG"
import os, sys
root = sys.argv[1]
os.makedirs(f"{root}/ccache/sub", exist_ok=True)
os.makedirs(f"{root}/Google", exist_ok=True)
with open(f"{root}/ccache/sub/big.bin", "wb") as f:
    f.truncate(80 * 1024 * 1024)
with open(f"{root}/Google/ignored.bin", "wb") as f:
    f.truncate(90 * 1024 * 1024)
with open(f"{root}/sparse-huge", "wb") as f:
    f.truncate(1024 * 1024 * 1024)
PY
fi
export BIG READ_HOME BIN STATE_ROOT

T="$BASE/leech-testdir"

log "checks 2–7, 11: stdio MCP (python driver)"
python3 - "$BIN" "$BASE" "$BIG" "$READ_HOME" "$STATE_ROOT" <<'PY'
import json, os, subprocess, sys, time, re, pathlib

BIN, BASE, BIG, READ_HOME, STATE_ROOT = sys.argv[1:6]
T = f"{BASE}/leech-testdir"
STATE = f"{STATE_ROOT}/stdio"
os.makedirs(STATE, exist_ok=True)
rm = lambda p: pathlib.Path(p).exists() and __import__("shutil").rmtree(p, ignore_errors=True)
rm(T)
os.makedirs(f"{T}/a/b", exist_ok=True)
os.makedirs(f"{T}/c", exist_ok=True)
os.makedirs(f"{T}/ccache/sub", exist_ok=True)
os.makedirs(f"{T}/Google", exist_ok=True)

def dd_zero(path, nbytes):
    with open(path, "wb") as f:
        f.write(b"\0" * nbytes)

dd_zero(f"{T}/a/b/f1", 5 * 1024 * 1024)
dd_zero(f"{T}/c/f2", 2 * 1024 * 1024)
dd_zero(f"{T}/c/f3", 1 * 1024 * 1024)
dd_zero(f"{T}/ccache/sub/child.bin", 800_000)
dd_zero(f"{T}/Google/sib.bin", 900_000)
dd_zero(f"{T}/solo.bin", 2 * 1024 * 1024)

def fail(msg):
    print(f"[accept] FAIL: {msg}", file=sys.stderr)
    sys.exit(1)

def server(extra):
    args = [
        BIN, "mcp", "--headless",
        "--automation-read-root", BIG,
        "--automation-read-root", T,
        "--state-dir", STATE,
        *extra,
    ]
    p = subprocess.Popen(
        args,
        stdin=subprocess.PIPE,
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        text=True,
        bufsize=1,
    )
    init = {
        "jsonrpc": "2.0",
        "id": 0,
        "method": "initialize",
        "params": {
            "protocolVersion": "2025-03-26",
            "capabilities": {},
            "clientInfo": {"name": "accept", "version": "0"},
        },
    }
    p.stdin.write(json.dumps(init) + "\n")
    p.stdin.flush()
    p.stdout.readline()
    p.stdin.write(json.dumps({"jsonrpc": "2.0", "method": "notifications/initialized"}) + "\n")
    p.stdin.flush()
    return p

nid = [0]

def rpc(p, name, args):
    nid[0] += 1
    req = {"jsonrpc": "2.0", "id": nid[0], "method": "tools/call", "params": {"name": name, "arguments": args}}
    p.stdin.write(json.dumps(req) + "\n")
    p.stdin.flush()
    line = p.stdout.readline()
    if not line:
        fail(f"no response for {name}")
    msg = json.loads(line)
    if msg.get("error"):
        fail(f"{name} rpc error: {msg['error']}")
    r = msg.get("result") or {}
    text = " ".join(c.get("text", "") for c in r.get("content", []))
    return r.get("isError"), text, r.get("structuredContent") or {}

def rpc_list(p):
    nid[0] += 1
    req = {"jsonrpc": "2.0", "id": nid[0], "method": "tools/list", "params": {}}
    p.stdin.write(json.dumps(req) + "\n")
    p.stdin.flush()
    return json.loads(p.stdout.readline())

def assert_cache_tools(p):
    err, _, st = rpc(p, "scan_path", {"path": BIG})
    if err:
        fail(f"scan_path: {st}")
    err, text, st = rpc(p, "largest_entries", {"path": BIG, "limit": 5, "kind": "folders"})
    if err or "cache entry missing" in text.lower():
        fail(f"largest_entries cache: {text}")
    if st.get("from_cache") is not True:
        fail(f"largest_entries from_cache not true: {st}")
    for tool, args in [
        ("cleanup_candidates", {"path": BIG}),
        ("reclaim_estimate", {"path": BIG, "limit": 5}),
        ("changes_since", {"path": BIG, "since": "last"}),
    ]:
        err, text, st = rpc(p, tool, args)
        if err or "cache entry missing" in text.lower():
            fail(f"{tool}: {text}")
        if st.get("from_cache") is not True:
            fail(f"{tool} from_cache not true: {st}")
    print("[accept] PASS: check 2 cache hits")

cache_extra = []
if os.uname().sysname != "Darwin":
    cache_extra = ["--cache-max-bytes", "500000000"]
p_cache = server(cache_extra)
assert_cache_tools(p_cache)
p_cache.kill()
p_cache.wait(timeout=5)

# check 3 subpath
p_sub = server(cache_extra)
rpc(p_sub, "scan_path", {"path": BIG})
err, text, st = rpc(p_sub, "largest_entries", {"path": f"{BIG}/ccache", "limit": 10, "kind": "folders", "min_bytes": 1})
if err:
    fail(f"subpath largest: {text}")
for row in st.get("rows", []):
    path = row.get("path", "")
    if "Google" in path and "ccache" not in path.split("/")[-1]:
        fail(f"subpath leak Google sibling: {path}")
if st.get("rows") and not any("ccache" in r.get("path", "") for r in st["rows"]):
    fail(f"subpath rows missing ccache: {st}")
print("[accept] PASS: check 3 subpath largest_entries")
p_sub.kill()
p_sub.wait(timeout=5)

# check 4 summaries (use BIG so ranked lists are non-empty when expected)
p_sum = server(cache_extra)
rpc(p_sum, "scan_path", {"path": BIG})
for tool, args in [
    ("largest_entries", {"path": BIG, "limit": 3}),
    ("cleanup_candidates", {"path": BIG}),
    ("reclaim_estimate", {"path": BIG, "limit": 3}),
]:
    err, text, st = rpc(p_sum, tool, args)
    if err:
        fail(f"{tool} summary: {text}")
    rows = st.get("rows") or []
    if rows and not re.search(r"\n- .+:", text):
        fail(f"{tool} summary missing '- path: size' line: {text!r}")

p_del = server([
    "--automation-write-root", T,
    "--allow-delete",
])
err, text, st = rpc(p_del, "plan_cleanup", {"method": "trash", "items": [f"{T}/c/f2"]})
if err:
    fail(f"plan_cleanup summary: {text}")
if "\n-" not in text and "- " not in text:
    fail(f"plan_cleanup summary missing item lines: {text!r}")
print("[accept] PASS: check 4 human summaries")
p_sum.kill()
p_sum.wait(timeout=5)
p_del.kill()
p_del.wait(timeout=5)

# check 5 disk_status
p_disk = server(["--automation-read-root", READ_HOME])
err, text, st = rpc(p_disk, "disk_status", {"path": "/"})
if err:
    fail(f"disk_status /: {text}")
if st.get("requested_path") != "/":
    fail(f"disk_status requested_path: {st.get('requested_path')!r}")
if not st.get("mount_point"):
    fail(f"disk_status mount_point missing: {st!r}")
if not st.get("volume_label"):
    fail(f"disk_status volume_label missing: {st!r}")
if not re.search(r"\d+(\.\d)?% used", text) and "local snapshots" not in text.lower():
    if "snapshot" not in text.lower():
        fail(f"disk_status summary missing rounded % or snapshots: {text!r}")
pct = st.get("capacity_percent")
if pct is not None:
    s = str(pct)
    if "." in s and len(s.split(".")[1]) > 1:
        fail(f"capacity_percent too precise: {pct}")
print("[accept] PASS: check 5 disk_status")
p_disk.kill()
p_disk.wait(timeout=5)

# check 6 list_snapshots {}
p_snap = server([])
rpc(p_snap, "scan_path", {"path": T})
rpc(p_snap, "scan_path", {"path": T, "refresh": True})
err, text, st = rpc(p_snap, "list_snapshots", {})
if err or "expected a JSON object" in text:
    fail(f"list_snapshots: isError={err} text={text!r}")
if "snapshots" not in st:
    fail(f"list_snapshots structured missing snapshots: {st}")
print("[accept] PASS: check 6 list_snapshots")
p_snap.kill()
p_snap.wait(timeout=5)

# check 11 list_local_snapshots without delete flags
p11 = server(["--automation-read-root", READ_HOME])
listed = rpc_list(p11)
tools = [t["name"] for t in listed.get("result", {}).get("tools", [])]
if "list_local_snapshots" not in tools:
    fail(f"list_local_snapshots not in tools/list: {tools}")
if "delete_local_snapshot" in tools:
    fail("delete_local_snapshot must not appear without --allow-delete")
err, text, st = rpc(p11, "list_local_snapshots", {})
if err:
    fail(f"list_local_snapshots call: {text}")
print("[accept] PASS: check 11 list_local_snapshots always read-only")
p11.kill()
p11.wait(timeout=5)

# check 7 gated cleanup
p_g = server([
    "--automation-read-root", T,
    "--automation-write-root", T,
    "--allow-delete",
    "--state-dir", f"{STATE}/gated",
])
os.makedirs(f"{STATE}/gated", exist_ok=True)

err, text, _ = rpc(p_g, "plan_cleanup", {"method": "trash", "items": ["/etc/passwd"]})
if not err or "no valid plan items" not in text:
    fail(f"7a outside root: err={err} text={text!r}")

err, text, _ = rpc(p_g, "plan_cleanup", {"method": "trash", "items": [f"{T}/../x"]})
if not err:
    fail(f"7b dotdot should error: {text!r}")

err, text, _ = rpc(p_g, "plan_cleanup", {"method": "delete", "items": [f"{T}/c/f3"]})
if not err or "permanent delete not enabled" not in text:
    fail(f"7c delete without flag: err={err} text={text!r}")

err, text, st = rpc(p_g, "plan_cleanup", {"method": "trash", "items": [f"{T}/a/b"]})
if err:
    fail(f"7d plan dir: {text}")
if not st.get("items_digest"):
    fail(f"7d items_digest missing: {st!r}")
items = st.get("items") or []
if not items or items[0].get("bytes", 0) < 5_000_000:
    fail(f"7d dir size: {items}")
phrase = st.get("confirm_phrase", "")
if "MOVE 1 ITEM TO TRASH" not in phrase:
    fail(f"7d phrase: {phrase!r}")
plan_id = st.get("plan_id")
err, text, _ = rpc(p_g, "apply_cleanup", {"plan_id": plan_id, "confirm": "WRONG"})
if not err or "confirm phrase mismatch" not in text:
    fail(f"7d wrong confirm: {text!r}")
err, text, st_apply = rpc(p_g, "apply_cleanup", {"plan_id": plan_id, "confirm": phrase})
if err:
    fail(f"7d apply: {text}")
if "Trash" not in text and "trash" not in text.lower():
    fail(f"7d apply should mention Trash: {text!r}")
if st_apply.get("moved_bytes", 0) < 5_000_000:
    fail(f"7d moved_bytes: {st_apply!r}")
if os.path.exists(f"{T}/a/b"):
    fail("7d dir should be gone")
audit = pathlib.Path(f"{STATE}/gated/audit.jsonl")
if audit.exists():
    body = audit.read_text()
    if "ok\":true" not in body.replace(" ", ""):
        fail(f"7d audit: {body!r}")
    if "moved_bytes" not in body:
        fail(f"7d audit missing moved_bytes: {body!r}")
err, text, _ = rpc(p_g, "apply_cleanup", {"plan_id": plan_id, "confirm": phrase})
if not err or "unknown plan_id" not in text:
    fail(f"7d replay plan: {text!r}")

err, text, st = rpc(p_g, "plan_cleanup", {"method": "trash", "items": [f"{T}/solo.bin"]})
if err:
    fail(f"7e plan file: {text}")
phrase2 = st["confirm_phrase"]
plan2 = st["plan_id"]
time.sleep(1.1)
with open(f"{T}/solo.bin", "ab") as f:
    f.write(b"\0" * 1000)
err, text, _ = rpc(p_g, "apply_cleanup", {"plan_id": plan2, "confirm": phrase2})
if not err or "applied nothing" not in text and "changed since plan" not in text:
    fail(f"7e apply should fail: err={err} text={text!r}")
if not os.path.exists(f"{T}/solo.bin"):
    fail("7e file should remain")

if not os.path.exists(f"{T}/a/b"):
    os.makedirs(f"{T}/a/b", exist_ok=True)
    dd_zero(f"{T}/a/b/f1", 5 * 1024 * 1024)
err, text, st = rpc(p_g, "plan_cleanup", {"method": "trash", "items": [f"{T}/c/f3", f"{T}/a/b"]})
phrase3 = st.get("confirm_phrase", "")
if "MOVE 2 ITEMS TO TRASH" not in phrase3:
    fail(f"7f phrase: {phrase3!r}")
plan3 = st["plan_id"]
err, text, _ = rpc(p_g, "apply_cleanup", {"plan_id": plan3, "confirm": phrase3})
if err:
    fail(f"7f apply: {text}")
print("[accept] PASS: check 7 gated cleanup")
p_g.kill()
p_g.wait(timeout=5)
PY

log "check 8–9: HTTP bearer auth"
HTTP_DIR="$BASE/http"
mkdir -p "$HTTP_DIR"
TOKEN_FILE="$HTTP_DIR/token"
STATE_HTTP="$HTTP_DIR/state"
PORT="${MCP_ACCEPT_PORT:-18765}"
BIND="127.0.0.1:$PORT"
python3 - <<'PY' "$TOKEN_FILE"
import os, secrets, sys
path = sys.argv[1]
tok = secrets.token_hex(32)
with open(path, "w") as f:
    f.write(tok)
os.chmod(path, 0o600)
PY

HTTP_LOG="$HTTP_DIR/server.log"
"$BIN" mcp --http "$BIND" --token-file "$TOKEN_FILE" \
  --automation-read-root "$T" \
  --state-dir "$STATE_HTTP" >"$HTTP_LOG" 2>&1 &
HTTP_PID=$!
sleep 1

http_post() {
  local auth="$1"
  local body="$2"
  local out="$HTTP_DIR/last.json"
  local code
  if [[ -z "$auth" ]]; then
    code=$(curl -sS -o "$out" -w "%{http_code}" -H "Content-Type: application/json" -X POST "http://$BIND/mcp" -d "$body")
  else
    code=$(curl -sS -o "$out" -w "%{http_code}" -H "Authorization: Bearer $auth" -H "Content-Type: application/json" -X POST "http://$BIND/mcp" -d "$body")
  fi
  echo "$code"
}

INIT='{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-03-26","capabilities":{},"clientInfo":{"name":"h","version":"0"}}}'
NOTIFY='{"jsonrpc":"2.0","method":"notifications/initialized"}'

c=$(http_post "" "$INIT")
[[ "$c" == "401" ]] || fail "check 8: no auth expected 401 got $c"
c=$(http_post "wrong-token" "$INIT")
[[ "$c" == "401" ]] || fail "check 8: wrong bearer expected 401 got $c"

TOKEN=$(<"$TOKEN_FILE")
c=$(http_post "$TOKEN" "$INIT")
[[ "$c" == "200" ]] || fail "check 8: init expected 200 got $c"
http_post "$TOKEN" "$NOTIFY" >/dev/null
SCAN='{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"scan_path","arguments":{"path":"'"$T"'"}}}'
http_post "$TOKEN" "$SCAN" >/dev/null
LARGE='{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"largest_entries","arguments":{"path":"'"$T"'","limit":3}}}'
http_post "$TOKEN" "$LARGE" >/dev/null
DISK='{"jsonrpc":"2.0","id":4,"method":"tools/call","params":{"name":"disk_status","arguments":{"path":"/"}}'
http_post "$TOKEN" "$DISK" >/dev/null
if grep -F "$TOKEN" "$HTTP_LOG" >/dev/null 2>&1; then
  fail "check 8: token leaked to server log"
fi
kill "$HTTP_PID" 2>/dev/null || true
wait "$HTTP_PID" 2>/dev/null || true
pass "check 8 HTTP auth + cache POSTs"

set +e
HTTP_FAIL_LOG="$HTTP_DIR/refuse.log"
"$BIN" mcp --http "$BIND" --automation-read-root "$T" 2>"$HTTP_FAIL_LOG" >/dev/null
rc=$?
set -e
[[ $rc -ne 0 ]] || fail "check 9: HTTP without token-file should refuse to start"
grep -qi token-file "$HTTP_FAIL_LOG" || fail "check 9: expected token-file message in: $(cat "$HTTP_FAIL_LOG")"
pass "check 9 HTTP requires token-file"

if [[ "$(uname -s)" == "Darwin" ]] && command -v tmutil >/dev/null 2>&1; then
  log "check 10 (macOS): list_local_snapshots vs tmutil"
  python3 - <<'PY' "$BIN" "$STATE_ROOT/tm" "$READ_HOME"
import json, subprocess, sys, os
BIN, STATE, READ_HOME = sys.argv[1:4]
p = subprocess.Popen(
    [BIN, "mcp", "--headless", "--automation-read-root", READ_HOME, "--state-dir", STATE],
    stdin=subprocess.PIPE, stdout=subprocess.PIPE, text=True, bufsize=1,
)
p.stdin.write(json.dumps({"jsonrpc":"2.0","id":0,"method":"initialize","params":{"protocolVersion":"2025-03-26","capabilities":{},"clientInfo":{"name":"t","version":"0"}}})+"\n")
p.stdin.flush()
p.stdout.readline()
p.stdin.write(json.dumps({"jsonrpc":"2.0","method":"notifications/initialized"})+"\n")
p.stdin.flush()
p.stdin.write(json.dumps({"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"list_local_snapshots","arguments":{}}})+"\n")
p.stdin.flush()
msg = json.loads(p.stdout.readline())
st = (msg.get("result") or {}).get("structuredContent") or {}
rows = st.get("snapshots") or st.get("rows") or (st if isinstance(st, list) else [])
ids = {r.get("id") for r in rows if isinstance(r, dict)}
tm = subprocess.check_output(["/usr/bin/tmutil", "listlocalsnapshots", "/"], text=True)
want = {ln.strip() for ln in tm.splitlines() if ln.strip().startswith("com.apple.")}
if ids != want and want - ids:
    print(f"tmutil only: {want - ids}", file=sys.stderr)
    sys.exit(1)
p.kill()
PY
  pass "check 10 tmutil names match"
else
  log "check 10: skip (not macOS or no tmutil)"
fi

log "ALL ACCEPTANCE CHECKS PASSED (workdir=$BASE)"