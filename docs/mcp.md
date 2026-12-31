# Leech MCP adapter

Leech exposes disk maintenance and scanning to AI agents over the [Model Context Protocol](https://modelcontextprotocol.io/) (JSON-RPC 2.0). Transport options:

- **stdio** (default): newline-delimited JSON-RPC on stdin/stdout
- **Streamable HTTP**: `POST /mcp` with JSON response bodies (for remote assistants such as Grok Bot)

## Running the server

### Read-only (scan + estimates)

```sh
leech mcp --headless --automation-read-root "$HOME"
```

### Maintenance agent (gated deletes)

Destructive tools require **both** granted write roots and explicit flags:

```sh
leech mcp --headless \
  --automation-read-root "$HOME" \
  --automation-write-root "$HOME/.cache" \
  --allow-delete \
  --state-dir "$HOME/.local/state/leech/mcp"
```

- `--allow-permanent-delete` — allow `apply_cleanup` with `method: "delete"` (otherwise trash-only)
- `--allow-snapshot-delete` — enables `delete_local_snapshot` only (`list_local_snapshots` is always read-only)
- `--protect PATH` — extra protected prefixes (in addition to defaults such as `~/`, `/System`, `/usr`, `/Applications`, active git checkouts)
- `--policy-file PATH` — JSON policy file (otherwise `<state-dir>/policy.json` if present). See [policy.example.json](policy.example.json).

Repeat `--automation-read-root` / `--automation-write-root` for multiple grants. Paths are resolved and `..` is rejected.

### Streamable HTTP (remote MCP)

```sh
echo "your-secret-token" > ~/.config/leech/mcp.token
chmod 600 ~/.config/leech/mcp.token
leech mcp --http 100.64.0.5:8765 --token-file ~/.config/leech/mcp.token \
  --automation-read-root "$HOME" \
  --state-dir "$HOME/.local/state/leech/mcp"
```

- HTTP mode **refuses to start** without `--token-file`
- Clients send `Authorization: Bearer <token>` on every `POST /mcp` request
- Leech compares tokens in **constant time** and never logs the secret
- Bind to your Tailscale interface (or `127.0.0.1`) as needed; same confinement flags as stdio
- One HTTP listener process holds **one shared `McpState`**: in-process scan cache (full `Disk` trees), plan store (`--plan-ttl`, default **1800** seconds / 30 minutes), and the on-disk snapshot index stay alive across connections and `POST` requests. Plans created on one request are valid on later requests until they expire.

**Scan cache (stdio and HTTP):**

- Completed scans are stored in memory (full `Disk` result) keyed by scan root.
- Cache hits (including sub-paths under a cached ancestor) **do not** touch the filesystem unless `refresh: true` on the tool or the entry is older than `--cache-ttl` (default **900** seconds / 15 minutes).
- LRU eviction bounds memory via `--cache-max-entries` (default **16**) and `--cache-max-bytes` (default **8_000_000_000**, estimated from scanned tree bytes).
- `ScanCache.scans_started` increments only on real `finish_scan_disk` runs (used in tests).

Example:

```sh
leech mcp --headless --automation-read-root "$HOME" --cache-ttl 900 --cache-max-entries 8 --plan-ttl 1800
```

**Human-readable sizes** in tool summaries use **decimal** KB/MB/GB (1000-based), not 1024-based KiB/MiB/GiB.

### macOS incremental scans (FSEvents)

On macOS, Leech can refresh in-process cache entries and on-disk snapshots using **FSEvents** instead of rereading the whole tree:

- **In-process cache**: `acquire_scan` still uses `cache_take` / `cache_put` keyed by `scan_root`. A hit returns the cached tree (`mode_used: "cache"`). On miss or `refresh`, incremental work patches the prior `CachedScan` `Disk` when a baseline exists, then writes the updated entry back (never bypassing the cache).
- **Persisted baseline**: Snapshot JSON (v2) stores `fsevents_last_id`, volume UUID, persistence flag, optional `disk_tree_file` (`.tree.json` beside the snapshot), and `scan_mode_used`. Incremental rescans load the latest bundle when no in-memory prior exists.
- **MCP `mode`** on scan tools: `auto` (default), `incremental`, or `full`. Optional `verify: true` runs a shadow full scan and reports `verify_drift_bytes` in diagnostics.
- **Fallbacks** to full scan include: non-macOS, missing baseline, snapshot older than `--incremental-max-age-days` (default **7**), FSEvents unavailable, volume UUID change, kernel/user dropped events, `MustScanSubDirs`, or non-persistent volume flags. Each fallback sets `fallback_reason` and a human-readable `fsevents_error_detail` (native collect failures use `fallback_reason: "fsevents_error"` plus the collect error text).
- **Full Disk Access**: Native FSEvents collection needs macOS permission to read change streams on the granted roots (same class of access as indexing tools).

CLI timing without MCP:

```sh
leech /System/Volumes/Data/Users/you --time --incremental
```

**Register in Grok Bot (or any remote MCP client):**

- URL: `https://<host>:<port>/mcp`
- Header: `Authorization: Bearer <contents of token file>`

### macOS LaunchAgent

Generate a plist snippet (adjust paths and flags):

```sh
leech mcp --print-launchd-plist --http 127.0.0.1:8765 --token-file ~/.config/leech/mcp.token \
  --automation-read-root "$HOME" --state-dir "$HOME/Library/Application Support/com.github.cyriltovena.leech/mcp"
```

Save to `~/Library/LaunchAgents/com.github.cyriltovena.leech.mcp.plist`, then `launchctl bootstrap gui/$UID ~/Library/LaunchAgents/com.github.cyriltovena.leech.mcp.plist`.

## Tools

### Always available (read-only)

| Tool | Purpose |
| --- | --- |
| `agent_folders` | Granted read/write roots and maintenance flags |
| `scan_path` | Scan `path`; optional `refresh`, `mode` (`auto`/`incremental`/`full`), `verify` |
| `largest_entries` | Largest entries under `path`; default `kind: "folders"` and `depth: 1` (direct children). Use `kind: "both"` and `depth` when you need files deeper in the tree. |
| `cleanup_candidates` | Rebuildable caches and similar paths |
| `volume_space` | Free/total bytes on the volume for `path` |
| `list_snapshots` | Persisted JSON scan snapshots under `--state-dir` |
| `changes_since` | Diff current scan vs a stored snapshot (`since`: `last`, unix time, or `24h`) |
| `disk_status` | Volume capacity for the requested path (echoed as `requested_path` with `mount_point` and `volume_label`), swap note, local snapshot count |
| `reclaim_estimate` | Ranked reclaim opportunities |
| `list_local_snapshots` | tmutil local snapshot names (macOS; empty list elsewhere) |
| `get_policy` | Active cleanup policy (custom file or built-in safe defaults) |
| `explain_disk_usage` | df vs du: live scan, purgeable space, local snapshots, unaccounted gap |
| `audit_git_worktrees` | Read-only git repo/worktree audit: dirty, unpushed, merged, symlink deps, size, owner |

Every read-only tool carries MCP annotations: `readOnlyHint: true`, `destructiveHint: false`, `idempotentHint: true`, `openWorldHint: false`, plus a human `title`.

Scan-related tools return `scanned_at_unix`, `from_cache`, and diagnostics (`mode_used`, `fallback_reason`, `fsevents_error_detail`, `changed_dirs`, `rescanned_bytes`, `fsevents_last_id`, optional `verify_drift_bytes`). Persisted snapshots live under the state dir (default: `~/Library/Application Support/com.github.cyriltovena.leech/mcp-snapshots` on macOS, XDG state on Linux, `%LOCALAPPDATA%` on Windows), pruned to ~30 JSON files per scan root.

### Gated destructive (flags required)

| Tool | Flags | Purpose |
| --- | --- | --- |
| `plan_cleanup` | `--allow-delete`, write roots | Validate paths; mint `plan_id`, `confirm_phrase`, `items_digest`, and `expires_at_unix` (`--plan-ttl`, default 30 min) |
| `apply_cleanup` | same | Trash or delete after exact confirm phrase; returns `moved_bytes` (planned size applied) and `freed_bytes` (actual `df` delta). Git checkouts are bundled to `<state_dir>/git-bundles/` before removal. Trash summaries note that space frees only after emptying Trash. |
| `delete_local_snapshot` | `--allow-delete` and `--allow-snapshot-delete` | Delete one `com.apple.TimeMachine.*` snapshot via plan |
| `plan_move_archive` | `--allow-delete`, write roots | Plan a verified copy or zstd archive; skips secret filenames; mint `plan_token` |
| `apply_move_archive` | same | Apply after `confirm: true`; SHA-256 verify; never copies secrets; source removal keeps skipped secret files |

Policy (`<state_dir>/policy.json` or `--policy-file`) is read-only input. `protected_paths`, `user_decisions` (`keep`/`skip`), and `other_bots` are skipped or flagged in `cleanup_candidates` and `reclaim_estimate`, and refused in `plan_cleanup` / `apply_cleanup`. `delete_local_snapshot` always refuses names matching `protected_snapshot_prefixes`, including `com.apple.os.update` when no policy file exists. `excluded_scan_paths` are never opened by MCP scans. `largest_entries` includes `owner` and `by_owner`; `changes_since` includes `owner_deltas`.

Destructive tools set `destructiveHint: true`. `apply_cleanup` and `delete_local_snapshot` expect approval cards in clients such as Grok Bot.

Structured results use `structuredContent` plus a short **human summary** string (sizes in GB, one line per item) suitable for cards or assistant relay.

### Audit log

Successful or attempted deletes append JSON lines to `$state_dir/audit.jsonl`:

```json
{"ts":1735660800,"path":"/path/removed","moved_bytes":12345,"freed_bytes":0,"ok":true}
```

## Client configuration

**Cursor** / project [`.mcp.json`](../.mcp.json) (stdio):

```json
{
  "mcpServers": {
    "leech": {
      "command": "leech",
      "args": ["mcp", "--automation-read-root", "/home/you"]
    }
  }
}
```

**Remote HTTP** (conceptual — your client’s remote-server form may differ):

```json
{
  "url": "https://100.64.0.5:8765/mcp",
  "headers": {
    "Authorization": "Bearer YOUR_TOKEN"
  }
}
```

## Implementation map

| Module | Role |
| --- | --- |
| `automation.blood` | Roots, launch flags, scan helpers |
| `mcp_adapter.blood` | Tool catalog, annotations, stdio loop |
| `mcp_http.blood` | Bearer auth, HTTP `/mcp`, LaunchAgent plist |
| `mcp_session.blood` | In-process scan cache (Disk + LRU + TTL) |
| `incremental.blood` | Scan modes, partial rescans, diagnostics |
| `fsevents.blood` | FSEvents flags, fake test backend, dir collapse |
| `disk_persist.blood` | `.tree.json` disk serialization for snapshots |
| `mcp_snapshots.blood` | Persisted snapshots and diffs |
| `mcp_maintenance.blood` | Disk status, reclaim, plans, tmutil, audit |
| `mcp_policy.blood` | Policy file schema, owner attribution, cleanup gates |
| `mcp_diskops.blood` | df vs du explanation, diskutil plist parse, gap history |

Build with Blood (`blood build` / `blood test`). The `leech` binary must be on `PATH` for MCP configs.

### Acceptance suite (run after every MCP fix)

From the repo root, with `blood` on `PATH`:

```sh
chmod +x tools/macos-mcp-acceptance.sh
tools/macos-mcp-acceptance.sh
```

With no argument, the script uses a temp workdir. On macOS it defaults the large read root to `~/Library/Caches`; on Linux CI it builds a sparse tree and may pass `--cache-max-bytes` so cache behavior is exercised without your machine paths.

The script runs `blood test`, `blood build -o leech`, asserts `blood` did not rewrite `package.lock` / `package.blood`, then stdio and HTTP MCP checks (gated cleanup, cache subpaths, summaries, `list_snapshots` with `{}`, bearer auth, and on macOS tmutil parity for `list_local_snapshots`). It never calls `delete_local_snapshot`.

### Headless MCP on Linux (CI / servers)

The full GUI `leech` binary links UI materials on Linux. This repo ships `packaging/material_linux_stub.c` so `blood build` can link on headless VMs (liquid shaders register as no-ops). For a full desktop build with working liquid shots, use `nix develop` (see `flake.nix`) so WebGPU/Vulkan deps match Blood UI.

**macOS GUI build (unchanged):**

```sh
blood build -o leech
./leech mcp --http 127.0.0.1:8765 --token-file ~/.config/leech/mcp.token --automation-read-root "$HOME"
```

**Optional MCP-only package** (no `ui` / `transfusion` deps): copy `docs/mcp-headless-package.blood.template` to `package.blood`, add `mcp_entry.blood` from the template comments, refresh `package.lock`, then `blood build -o leech-mcp`.

**HTTP smoke test** (after build):

```sh
chmod +x tools/mcp-http-e2e.sh
LEECH_BIN=./leech tools/mcp-http-e2e.sh
```

The script writes a curl transcript (`initialize`, `tools/list`, `disk_status`, `scan_path`, `plan_cleanup`, `apply_cleanup` to trash on Linux).