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

def server(extra, env=None):
    args = [
        BIN, "mcp", "--headless",
        "--automation-read-root", BIG,
        "--automation-read-root", T,
        "--state-dir", STATE,
        *extra,
    ]
    pop_env = os.environ.copy()
    if env:
        pop_env.update(env)
    p = subprocess.Popen(
        args,
        stdin=subprocess.PIPE,
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        text=True,
        bufsize=1,
        env=pop_env,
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

# check 12: incremental scan modes (FSEvents on macOS; fake env on Linux)
INC = f"{T}/incremental-root"
rm(INC)
os.makedirs(f"{INC}/sub", exist_ok=True)
dd_zero(f"{INC}/sub/base.bin", 100_000)
STATE_INC = f"{STATE}/incremental"
os.makedirs(STATE_INC, exist_ok=True)
is_darwin = os.uname().sysname == "Darwin"
inc_extra = ["--state-dir", STATE_INC, "--incremental-max-age-days", "7"]
if not is_darwin:
    inc_extra += ["--cache-max-bytes", "500000000"]

def fake_seed_env():
    if is_darwin:
        return {}
    return {"LEECH_MCP_FSEVENTS_FAKE": "1"}

def fake_event_env(path):
    if is_darwin:
        return {}
    return {"LEECH_MCP_FSEVENTS_FAKE_PATH": path}

# 12a: full baseline then incremental after touching a file
p_inc_full = server(inc_extra, fake_seed_env())
err, _, st_full = rpc(p_inc_full, "scan_path", {"path": INC, "mode": "full"})
if err:
    fail(f"12a full scan: {st_full}")
if is_darwin and not st_full.get("fsevents_last_id"):
    fail(f"12a full scan missing fsevents_last_id (baseline): {st_full!r}")
total_after_full = (st_full.get("report") or {}).get("total_bytes")
if total_after_full is None:
    fail(f"12a missing total_bytes: {st_full!r}")
p_inc_full.kill()
p_inc_full.wait(timeout=5)

touched = f"{INC}/sub/touched.bin"
with open(touched, "wb") as f:
    f.write(b"\0" * 400_000)
if is_darwin:
    time.sleep(2)
p_inc = server(inc_extra, fake_event_env(touched))
err, _, st_inc = rpc(p_inc, "scan_path", {"path": INC, "mode": "incremental"})
if err:
    fail(f"12a incremental: {st_inc}")
if st_inc.get("mode_used") != "incremental":
    detail = st_inc.get("fsevents_error_detail") or ""
    fb = st_inc.get("fallback_reason") or ""
    fail(f"12a mode_used: {st_inc.get('mode_used')!r} fallback={fb!r} detail={detail!r} body={st_inc!r}")
changed = st_inc.get("changed_dirs") or []
if len(changed) < 1:
    fail(f"12a changed_dirs: {changed!r}")
if is_darwin and not any("sub" in d for d in changed):
    fail(f"12a changed_dirs missing subdir on macOS: {changed!r}")
total_inc = (st_inc.get("report") or {}).get("total_bytes", st_inc.get("total_bytes"))
if total_inc is None:
    fail(f"12a incremental total missing: {st_inc!r}")
expected_min = total_after_full + 300_000
if total_inc < expected_min:
    fail(f"12a total too small: full={total_after_full} inc={total_inc} expected>={expected_min}")
print("[accept] PASS: check 12a incremental after touch")

def make_snapshot_stale(state_dir, scanned_at=1):
    idx_path = f"{state_dir}/snapshot-index.json"
    if not os.path.isfile(idx_path):
        fail(f"missing snapshot index: {idx_path}")
    with open(idx_path, encoding="utf-8") as f:
        idx = json.load(f)
    for entry in idx.get("entries", []):
        entry["scanned_at_unix"] = scanned_at
        snap_path = entry.get("path")
        if snap_path and os.path.isfile(snap_path):
            with open(snap_path, encoding="utf-8") as sf:
                snap = json.load(sf)
            snap["scanned_at_unix"] = scanned_at
            with open(snap_path, "w", encoding="utf-8") as sf:
                json.dump(snap, sf)
    with open(idx_path, "w", encoding="utf-8") as f:
        json.dump(idx, f)

# 12b: auto falls back without baseline (or snapshot too old)
FB_STATE = f"{STATE}/incremental-fallback"
os.makedirs(FB_STATE, exist_ok=True)
p_fb = server(
    ["--state-dir", FB_STATE, "--incremental-max-age-days", "1"],
    fake_seed_env(),
)
rpc(p_fb, "scan_path", {"path": INC, "mode": "full", "refresh": True})
make_snapshot_stale(FB_STATE, scanned_at=1)
p_fb.kill()
p_fb.wait(timeout=5)
p_fb = server(
    ["--state-dir", FB_STATE, "--incremental-max-age-days", "1"],
    fake_seed_env(),
)
err, _, st_old = rpc(p_fb, "scan_path", {"path": INC, "mode": "auto"})
if err:
    fail(f"12b auto old snapshot: {st_old}")
reason = st_old.get("fallback_reason") or ""
if reason != "SnapshotTooOld":
    fail(f"12b expected SnapshotTooOld fallback: {st_old!r}")
if st_old.get("mode_used") != "full":
    fail(f"12b mode_used after SnapshotTooOld: {st_old.get('mode_used')!r}")
STATE_FRESH = f"{STATE}/incremental-nobase"
os.makedirs(STATE_FRESH, exist_ok=True)
p_nb = server(["--state-dir", STATE_FRESH], fake_seed_env())
err, _, st_nb = rpc(p_nb, "scan_path", {"path": INC, "mode": "incremental"})
if err:
    fail(f"12b no baseline: {st_nb}")
if st_nb.get("fallback_reason") not in ("NoFSEventsBaseline", "NoSnapshot"):
    fail(f"12b expected no-baseline fallback: {st_nb!r}")
if st_nb.get("mode_used") != "full":
    fail(f"12b mode_used without baseline: {st_nb.get('mode_used')!r}")
print("[accept] PASS: check 12b auto/incremental fallback")

# 12c: verify=true reports zero drift vs shadow full scan
STATE_VER = f"{STATE}/incremental-verify"
os.makedirs(STATE_VER, exist_ok=True)
ver_extra = ["--state-dir", STATE_VER, "--incremental-max-age-days", "7"]
if not is_darwin:
    ver_extra += ["--cache-max-bytes", "500000000"]
p_ver_full = server(ver_extra, fake_seed_env())
rpc(p_ver_full, "scan_path", {"path": INC, "mode": "full", "refresh": True})
p_ver_full.kill()
p_ver_full.wait(timeout=5)
p_ver = server(ver_extra, fake_event_env(touched))
err, _, st_v = rpc(p_ver, "scan_path", {"path": INC, "mode": "incremental", "verify": True})
if err:
    fail(f"12c verify scan: {st_v}")
drift = st_v.get("verify_drift_bytes")
if drift is not None and drift != 0:
    fail(f"12c verify_drift_bytes: {drift!r}")
print("[accept] PASS: check 12c verify zero drift")

# 12d: cache hit reports mode_used cache
p_cache2 = server(inc_extra + ["--cache-ttl", "900"], fake_seed_env())
err, _, st_c1 = rpc(p_cache2, "scan_path", {"path": INC, "mode": "full"})
if err:
    fail(f"12d warm cache: {st_c1}")
err, _, st_c2 = rpc(p_cache2, "scan_path", {"path": INC})
if err:
    fail(f"12d cache hit: {st_c2}")
if st_c2.get("from_cache") is not True:
    fail(f"12d from_cache: {st_c2!r}")
if st_c2.get("mode_used") != "cache":
    fail(f"12d mode_used cache: {st_c2.get('mode_used')!r}")
print("[accept] PASS: check 12d cache mode_used")
for proc in (p_inc, p_fb, p_nb, p_ver, p_cache2):
    proc.kill()
    proc.wait(timeout=5)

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

log "checks 13–18: PR3 disk-ops MCP tools"
python3 - "$BIN" "$BASE" <<'PY'
import json, os, subprocess, sys, time, pathlib, shutil, hashlib

BIN, BASE = sys.argv[1:3]
IS_DARWIN = sys.platform == "darwin"

def fail(msg):
    print(f"[accept] FAIL: {msg}", file=sys.stderr)
    sys.exit(1)

def git_bin():
    return "/usr/bin/git" if IS_DARWIN else "git"

def run_git(args, cwd=None):
    cmd = [git_bin(), *args]
    subprocess.check_call(cmd, cwd=cwd, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)

def server(read_roots, extra, state, write_roots=None):
    args = [BIN, "mcp", "--headless", "--state-dir", state]
    for r in read_roots:
        args.extend(["--automation-read-root", r])
    for w in (write_roots or []):
        args.extend(["--automation-write-root", w])
    args.extend(extra)
    p = subprocess.Popen(
        args,
        stdin=subprocess.PIPE,
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        text=True,
        bufsize=1,
    )
    p.stdin.write(json.dumps({
        "jsonrpc": "2.0", "id": 0, "method": "initialize",
        "params": {"protocolVersion": "2025-03-26", "capabilities": {}, "clientInfo": {"name": "accept", "version": "0"}},
    }) + "\n")
    p.stdin.flush()
    p.stdout.readline()
    p.stdin.write(json.dumps({"jsonrpc": "2.0", "method": "notifications/initialized"}) + "\n")
    p.stdin.flush()
    return p

nid = [100]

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

def stop(p):
    p.kill()
    p.wait(timeout=5)

# --- check 13: policy enforcement ---
P13 = f"{BASE}/pr3-policy"
shutil.rmtree(P13, ignore_errors=True)
os.makedirs(f"{P13}/keep-bot/node_modules/pkg", exist_ok=True)
os.makedirs(f"{P13}/mine/node_modules/pkg", exist_ok=True)
os.makedirs(f"{P13}/Downloads", exist_ok=True)
os.makedirs(f"{P13}/state", exist_ok=True)
open(f"{P13}/keep-bot/package.json", "w").write("{}")
open(f"{P13}/mine/package.json", "w").write("{}")
with open(f"{P13}/keep-bot/node_modules/pkg/x.bin", "wb") as f:
    f.write(b"\0" * 200_000)
with open(f"{P13}/mine/node_modules/pkg/y.bin", "wb") as f:
    f.write(b"\0" * 200_000)
open(f"{P13}/Downloads/clip.mkv", "wb").write(b"mkv")
policy = {
    "protected_paths": [f"{P13}/keep-bot"],
    "user_decisions": [{
        "id": "keep-mkv",
        "path_prefix": f"{P13}/Downloads",
        "file_ext": ".mkv",
        "action": "keep",
        "reason": "User decision: keep MKV files",
    }],
}
with open(f"{P13}/state/policy.json", "w") as f:
    json.dump(policy, f)

p13 = server([P13], ["--allow-delete", "--automation-write-root", P13], f"{P13}/state", [P13])
err, text, st = rpc(p13, "get_policy", {})
if err:
    fail(f"13 get_policy: {text}")
if not st.get("found_custom_file"):
    fail(f"13 get_policy missing custom file: {st!r}")
pol = st.get("policy") or {}
prot = " ".join(pol.get("protected_paths") or [])
if "keep-bot" not in prot:
    fail(f"13 get_policy protected_paths: {pol!r}")
decs = pol.get("user_decisions") or []
if not any((d.get("file_ext") or "").endswith("mkv") or "mkv" in (d.get("reason") or "").lower() for d in decs):
    fail(f"13 get_policy MKV decision: {decs!r}")

err, text, st = rpc(p13, "cleanup_candidates", {"path": P13})
if err:
    fail(f"13 cleanup_candidates: {text}")
rows = st.get("rows") or []
skipped = st.get("policy_skipped") or []
bot_flagged = any("keep-bot" in (s.get("path") or "") for s in skipped)
for row in rows:
    if "keep-bot" in (row.get("path") or ""):
        if row.get("matched") is False or row.get("inspect_only") is True:
            bot_flagged = True
if not bot_flagged:
    fail(f"13 cleanup_candidates did not flag keep-bot: rows={rows!r} skipped={skipped!r}")

err, text, st = rpc(p13, "reclaim_estimate", {"path": P13, "limit": 50})
if err:
    fail(f"13 reclaim_estimate: {text}")
rrows = st.get("rows") or []
rskip = st.get("policy_skipped") or []
bot_reclaim = any("keep-bot" in (s.get("path") or "") for s in rskip)
for row in rrows:
    if "keep-bot" in (row.get("path") or "") and row.get("inspect_only") is True:
        bot_reclaim = True
if not bot_reclaim:
    fail(f"13 reclaim_estimate did not flag keep-bot: {st!r}")

err, text, _ = rpc(p13, "plan_cleanup", {"method": "trash", "items": [f"{P13}/keep-bot/node_modules"]})
if not err:
    fail(f"13 plan_cleanup should refuse protected folder: {text!r}")
err, text, _ = rpc(p13, "plan_cleanup", {"method": "trash", "items": [f"{P13}/Downloads/clip.mkv"]})
if not err:
    fail(f"13 plan_cleanup should refuse keep-MKV: {text!r}")
print("[accept] PASS: check 13 policy enforcement")
stop(p13)

# --- check 14: owner attribution ---
P14 = f"{BASE}/pr3-owners"
shutil.rmtree(P14, ignore_errors=True)
os.makedirs(f"{P14}/alpha", exist_ok=True)
os.makedirs(f"{P14}/beta", exist_ok=True)
os.makedirs(f"{P14}/state", exist_ok=True)
with open(f"{P14}/alpha/big.bin", "wb") as f:
    f.write(b"\0" * 8000)
with open(f"{P14}/beta/small.bin", "wb") as f:
    f.write(b"\0" * 2000)
p14 = server([P14], [], f"{P14}/state")
err, text, st = rpc(p14, "largest_entries", {"path": P14, "limit": 10, "kind": "folders", "min_bytes": 1})
if err:
    fail(f"14 largest_entries: {text}")
lrows = st.get("rows") or []
if not lrows or not all(r.get("owner") for r in lrows):
    fail(f"14 largest_entries missing owner: {lrows!r}")
if not (st.get("by_owner") or []):
    fail(f"14 largest_entries missing by_owner: {st!r}")
err, text, _ = rpc(p14, "scan_path", {"path": P14, "mode": "full"})
if err:
    fail(f"14 scan_path: {text}")
time.sleep(1.1)
with open(f"{P14}/alpha/added.bin", "wb") as f:
    f.write(b"\0" * 5000)
err, text, st = rpc(p14, "changes_since", {"path": P14, "since": "last", "refresh": True, "min_delta_bytes": 1})
if err:
    fail(f"14 changes_since: {text}")
deltas = st.get("owner_deltas") or []
if not deltas:
    fail(f"14 changes_since missing owner_deltas: {st!r}")
if not any("delta_bytes" in d and "owner" in d for d in deltas):
    fail(f"14 owner_deltas shape: {deltas!r}")
print("[accept] PASS: check 14 owner attribution")
stop(p14)

# --- check 15: explain_disk_usage ---
P15 = f"{BASE}/pr3-explain"
shutil.rmtree(P15, ignore_errors=True)
os.makedirs(f"{P15}/data", exist_ok=True)
os.makedirs(f"{P15}/state", exist_ok=True)
with open(f"{P15}/data/blob.bin", "wb") as f:
    f.write(b"\0" * 4096)
p15 = server([P15], [], f"{P15}/state")
err, text, st = rpc(p15, "explain_disk_usage", {"path": P15, "mode": "full"})
if err:
    fail(f"15 explain_disk_usage: {text}")
for key in ("df_used_bytes", "live_scanned_bytes", "unaccounted_gap_bytes"):
    if key not in st or not isinstance(st.get(key), int):
        fail(f"15 missing {key}: {st!r}")
snaps = st.get("local_snapshots") or {}
if "count" not in snaps:
    fail(f"15 local_snapshots_count missing: {st!r}")
if IS_DARWIN:
    if "purgeable_bytes" not in st:
        fail(f"15 purgeable_bytes missing on Darwin: {st!r}")
print("[accept] PASS: check 15 explain_disk_usage")
stop(p15)

# --- check 16: audit_git_worktrees + bundle backup ---
P16 = f"{BASE}/pr3-git"
shutil.rmtree(P16, ignore_errors=True)
os.makedirs(P16, exist_ok=True)
main = f"{P16}/main"
side = f"{P16}/side"
run_git(["init", "-q", "-b", "main", main])
open(f"{main}/.gitignore", "w").write("node_modules\n")
run_git(["-C", main, "add", ".gitignore"])
run_git(["-C", main, "-c", "user.name=Test", "-c", "user.email=t@example.org", "-c", "commit.gpgsign=false", "commit", "-qm", "base"])
run_git(["-C", main, "worktree", "add", "-qb", "side", side])
os.makedirs(f"{P16}/shared-modules", exist_ok=True)
open(f"{P16}/shared-modules/pkg.js", "w").write("ok")
os.symlink(f"{P16}/shared-modules", f"{side}/node_modules")
open(f"{side}/dirty.txt", "w").write("dirty")
os.makedirs(f"{P16}/state", exist_ok=True)
p16 = server([P16], ["--allow-delete", "--automation-write-root", P16], f"{P16}/state", [P16])
err, text, st = rpc(p16, "audit_git_worktrees", {"path": P16})
if err:
    fail(f"16 audit_git_worktrees: {text}")
wts = st.get("worktrees") or []
side_row = next((w for w in wts if w.get("path", "").rstrip("/").endswith("/side") or w.get("path") == side), None)
if not side_row:
    fail(f"16 missing side worktree: {wts!r}")
if side_row.get("is_worktree") is not True:
    fail(f"16 is_worktree: {side_row!r}")
if side_row.get("is_dirty") is not True:
    fail(f"16 is_dirty: {side_row!r}")
deps = side_row.get("symlink_dependencies") or []
if not any((d.get("kind") == "node_modules") or str(d.get("link_path") or "").endswith("node_modules") for d in deps):
    fail(f"16 symlink_dependencies: {side_row!r}")
if not isinstance(side_row.get("size_bytes"), int) or side_row.get("size_bytes") <= 0:
    fail(f"16 size_bytes: {side_row!r}")
if not side_row.get("owner"):
    fail(f"16 owner: {side_row!r}")
os.remove(f"{side}/dirty.txt")
err, text, plan = rpc(p16, "plan_cleanup", {"method": "trash", "items": [side]})
if err:
    fail(f"16 plan_cleanup worktree: {text}")
items = plan.get("items") or []
if not items or not items[0].get("requires_git_bundle"):
    fail(f"16 plan missing git bundle: {plan!r}")
bundle_planned = items[0].get("backup_bundle_path") or ""
if "git-bundles" not in bundle_planned:
    fail(f"16 backup_bundle_path: {plan!r}")
phrase = plan.get("confirm_phrase")
plan_id = plan.get("plan_id")
err, text, applied = rpc(p16, "apply_cleanup", {"plan_id": plan_id, "confirm": phrase})
if err:
    fail(f"16 apply_cleanup: {text}")
bundles = applied.get("backup_bundle_paths") or []
if not bundles or not os.path.exists(bundles[0]):
    fail(f"16 bundle missing after apply: {applied!r}")
if os.path.exists(side):
    fail("16 worktree still present after apply")
print("[accept] PASS: check 16 audit_git_worktrees + bundle backup")
stop(p16)

# --- check 17: plan_move_archive + apply_move_archive ---
def sha256_file(path):
    h = hashlib.sha256()
    with open(path, "rb") as f:
        h.update(f.read())
    return h.hexdigest()

def move_case(tag, compress, remove_source):
    root = f"{BASE}/pr3-move-{tag}"
    shutil.rmtree(root, ignore_errors=True)
    src = f"{root}/source"
    dst = f"{root}/target"
    os.makedirs(src, exist_ok=True)
    os.makedirs(dst, exist_ok=True)
    os.makedirs(f"{root}/state", exist_ok=True)
    open(f"{src}/hello.txt", "w").write("hello-move")
    open(f"{src}/.env", "w").write("dummy-env")
    open(f"{src}/secret.key", "w").write("dummy-key")
    proc = server([root], ["--allow-delete", "--automation-write-root", root], f"{root}/state", [root])
    err, text, plan = rpc(proc, "plan_move_archive", {
        "source_path": src,
        "target_dir": dst,
        "compress": compress,
        "remove_source": remove_source,
        "verify_sha256": True,
    })
    if err:
        fail(f"17 plan_move_archive {tag}: {text}")
    skipped = plan.get("skipped_secrets") or []
    skipped_join = " ".join(skipped)
    if ".env" not in skipped_join or "secret.key" not in skipped_join:
        fail(f"17 skipped_secrets {tag}: {skipped!r}")
    token = plan.get("plan_token")
    err, text, out = rpc(proc, "apply_move_archive", {"plan_token": token, "confirm": True})
    if err:
        fail(f"17 apply_move_archive {tag}: {text}")
    if out.get("verified") is not True:
        fail(f"17 verify {tag}: {out!r}")
    dest_path = out.get("destination_path") or plan.get("destination_path")
    if compress == "none":
        copied = f"{dest_path}/hello.txt" if os.path.isdir(dest_path) else dest_path
        if not os.path.exists(f"{dst}/source/hello.txt") and not os.path.exists(copied):
            fail(f"17 copied file missing {tag}: dest={dest_path}")
        hello = f"{dst}/source/hello.txt" if os.path.exists(f"{dst}/source/hello.txt") else copied
        if sha256_file(f"{src}/hello.txt" if os.path.exists(f"{src}/hello.txt") else hello) != sha256_file(hello):
            fail(f"17 sha256 mismatch {tag}")
        if os.path.exists(f"{dst}/source/.env") or os.path.exists(f"{dst}/source/secret.key"):
            fail(f"17 secrets copied {tag}")
    else:
        if not dest_path or not os.path.exists(dest_path):
            fail(f"17 zstd archive missing {tag}: {out!r}")
        if out.get("archive_sha256") in (None, ""):
            fail(f"17 zstd archive_sha256 {tag}: {out!r}")
    if remove_source:
        if os.path.exists(f"{src}/hello.txt"):
            fail(f"17 source hello still present {tag}")
        if not os.path.exists(f"{src}/.env") or not os.path.exists(f"{src}/secret.key"):
            fail(f"17 secrets should be retained on source {tag}")
        if out.get("source_retained_due_to_secrets") is not True:
            fail(f"17 source_retained_due_to_secrets {tag}: {out!r}")
    else:
        if not os.path.exists(f"{src}/hello.txt"):
            fail(f"17 source removed too early {tag}")
    stop(proc)

move_case("plain", "none", False)
move_case("plain-rm", "none", True)
zstd_ok = any(os.path.exists(p) for p in ("/opt/homebrew/bin/zstd", "/usr/local/bin/zstd", "/usr/bin/zstd")) or shutil.which("zstd")
if zstd_ok:
    move_case("zstd", "zstd", False)
else:
    print("[accept] SKIP: check 17 zstd (zstd not installed)")
print("[accept] PASS: check 17 plan_move_archive + apply_move_archive")

# --- check 18: disk_report ---
P18 = f"{BASE}/pr3-report"
shutil.rmtree(P18, ignore_errors=True)
os.makedirs(f"{P18}/alpha", exist_ok=True)
os.makedirs(f"{P18}/keep-bot/node_modules/pkg", exist_ok=True)
os.makedirs(f"{P18}/mine/node_modules/pkg", exist_ok=True)
os.makedirs(f"{P18}/state", exist_ok=True)
with open(f"{P18}/alpha/big.bin", "wb") as f:
    f.write(b"\0" * 8000)
open(f"{P18}/keep-bot/package.json", "w").write("{}")
open(f"{P18}/mine/package.json", "w").write("{}")
with open(f"{P18}/keep-bot/node_modules/pkg/x.bin", "wb") as f:
    f.write(b"\0" * 200_000)
with open(f"{P18}/mine/node_modules/pkg/y.bin", "wb") as f:
    f.write(b"\0" * 200_000)
with open(f"{P18}/state/policy.json", "w") as f:
    json.dump({"protected_paths": [f"{P18}/keep-bot"], "other_bots": [{"name": "keep-bot", "path_prefix": f"{P18}/keep-bot"}]}, f)
p18 = server([P18], [], f"{P18}/state")
err, text, st = rpc(p18, "disk_report", {"path": P18, "mode": "full"})
if err:
    fail(f"18 disk_report: {text}")
if st.get("threshold_gb") != 50:
    fail(f"18 default threshold_gb: {st.get('threshold_gb')!r}")
if not isinstance(st.get("below_threshold"), bool):
    fail(f"18 below_threshold: {st!r}")
users = st.get("top_space_users") or []
if not users or not all(u.get("owner") and u.get("name") for u in users):
    fail(f"18 top_space_users: {users!r}")
chg = st.get("changes_since_last_report") or {}
if chg.get("has_previous") is not False:
    fail(f"18 first report should have no previous: {chg!r}")
dfdu = st.get("df_vs_du") or {}
for key in ("live_scanned_bytes", "purgeable_bytes", "local_snapshots_count", "unaccounted_gap_bytes"):
    if key not in dfdu:
        fail(f"18 df_vs_du missing {key}: {dfdu!r}")
proposed = st.get("proposed_cleanups") or []
if any("keep-bot" in (c.get("path") or "") for c in proposed):
    fail(f"18 proposed keep-bot: {proposed!r}")
skipped = st.get("policy_skipped_items") or []
if not any("keep-bot" in (s.get("path") or "") for s in skipped):
    fail(f"18 policy_skipped_items: {st!r}")
if not any("mine" in (c.get("path") or "") for c in proposed):
    fail(f"18 mine cleanup missing: {proposed!r}")
time.sleep(1.1)
with open(f"{P18}/alpha/added.bin", "wb") as f:
    f.write(b"\0" * 6000)
err, text, st2 = rpc(p18, "disk_report", {"path": P18, "refresh": True, "mode": "full"})
if err:
    fail(f"18 second disk_report: {text}")
chg2 = st2.get("changes_since_last_report") or {}
if chg2.get("has_previous") is not True:
    fail(f"18 second report missing previous: {chg2!r}")
if not os.path.exists(f"{P18}/state/last-disk-report.json"):
    fail("18 last-disk-report.json missing")
print("[accept] PASS: check 18 disk_report")
stop(p18)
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