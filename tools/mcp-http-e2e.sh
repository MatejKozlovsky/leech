#!/usr/bin/env bash
# End-to-end curl transcript for `leech mcp --http` (Linux trash apply).
# Requires a built `leech` on PATH or LEECH_BIN. Prefer: nix develop -c blood build -o leech
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
BIN="${LEECH_BIN:-$ROOT/leech}"
if ! command -v "$BIN" >/dev/null 2>&1 && [[ ! -x "$BIN" ]]; then
  echo "missing leech binary; set LEECH_BIN or build with: nix develop -c blood build -o leech" >&2
  exit 1
fi
WORKDIR="$(mktemp -d)"
trap 'rm -rf "$WORKDIR"' EXIT
TOKEN_FILE="$WORKDIR/token"
STATE_DIR="$WORKDIR/state"
SCAN_ROOT="$WORKDIR/home"
mkdir -p "$STATE_DIR" "$SCAN_ROOT/junk"
echo test-token >"$TOKEN_FILE"
echo garbage >"$SCAN_ROOT/junk/remove-me.txt"
PORT="${MCP_E2E_PORT:-18765}"
BIND="127.0.0.1:$PORT"
export TRANSCRIPT="$WORKDIR/transcript.txt"
: >"$TRANSCRIPT"
log() { echo "$@" | tee -a "$TRANSCRIPT"; }
rpc() {
  local id="$1" body="$2"
  log "==> POST /mcp (id=$id)"
  log "$body"
  curl -sS -D "$WORKDIR/headers.txt" -o "$WORKDIR/out.json" \
    -H "Authorization: Bearer test-token" \
    -H "Content-Type: application/json" \
    -X POST "http://$BIND/mcp" \
    -d "$body"
  log "<== $(head -1 "$WORKDIR/headers.txt")"
  log "$(cat "$WORKDIR/out.json")"
  log ""
}
"$BIN" mcp --http "$BIND" --token-file "$TOKEN_FILE" \
  --automation-read-root "$SCAN_ROOT" \
  --automation-write-root "$SCAN_ROOT" \
  --allow-delete \
  --state-dir "$STATE_DIR" &
SVR=$!
sleep 1
rpc 1 '{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-11-25","capabilities":{},"clientInfo":{"name":"e2e","version":"1"}}}'
rpc 0 '{"jsonrpc":"2.0","method":"notifications/initialized"}'
rpc 2 '{"jsonrpc":"2.0","id":2,"method":"tools/list","params":{}}'
rpc 3 '{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"disk_status","arguments":{"path":"'"$SCAN_ROOT"'"}}}'
rpc 4 '{"jsonrpc":"2.0","id":4,"method":"tools/call","params":{"name":"scan_path","arguments":{"path":"'"$SCAN_ROOT"'"}}}'
rpc 5 '{"jsonrpc":"2.0","id":5,"method":"tools/call","params":{"name":"plan_cleanup","arguments":{"method":"trash","items":["'"$SCAN_ROOT/junk"'"]}}}'
PLAN_JSON="$(cat "$WORKDIR/out.json")"
PLAN_ID="$(echo "$PLAN_JSON" | sed -n 's/.*"plan_id":"\([^"]*\)".*/\1/p' | head -1)"
CONFIRM="$(echo "$PLAN_JSON" | sed -n 's/.*"confirm_phrase":"\([^"]*\)".*/\1/p' | head -1)"
rpc 6 '{"jsonrpc":"2.0","id":6,"method":"tools/call","params":{"name":"apply_cleanup","arguments":{"plan_id":"'"$PLAN_ID"'","confirm":"'"$CONFIRM"'"}}}'
kill "$SVR" 2>/dev/null || true
wait "$SVR" 2>/dev/null || true
if [[ -f "$SCAN_ROOT/junk/remove-me.txt" ]]; then
  log "FAIL: file still present after apply_cleanup"
  exit 1
fi
log "OK: trash apply removed junk file"
mkdir -p /opt/cursor/artifacts 2>/dev/null || true
cp "$TRANSCRIPT" /opt/cursor/artifacts/mcp-http-e2e-transcript.txt 2>/dev/null || cp "$TRANSCRIPT" "$ROOT/mcp-http-e2e-transcript.txt"
echo "Transcript: ${TRANSCRIPT}"