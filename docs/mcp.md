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
| `disk_report` | Morning-check payload: free space vs GiB threshold, top owners, changes since last report, df vs du, policy-filtered cleanup proposals |

Every read-only tool carries MCP annotations: `readOnlyHint: true`, `destructiveHint: false`, `idempotentHint: true`, `openWorldHint: false`, plus a human `title`.

Scan-related tools return `scanned_at_unix`, `from_cache`, and diagnostics (`mode_used`, `fallback_reason`, `fsevents_error_detail`, `changed_dirs`, `rescanned_bytes`, `fsevents_last_id`, optional `verify_drift_bytes`). Persisted snapshots live under the state dir (default: `~/Library/Application Support/com.github.cyriltovena.leech/mcp-snapshots` on macOS, XDG state on Linux, `%LOCALAPPDATA%` on Windows), pruned to ~30 JSON files per scan root.

### Gated destructive (flags required)

| Tool | Flags | Purpose |
| --- | --- | --- |
| `plan_cleanup` | `--allow-delete`, write roots | Validate paths; mint `plan_id`, `confirm_phrase`, `items_digest`, and `expires_at_unix` (`--plan-ttl`, default 30 min) |
| `apply_cleanup` | same | Trash or delete after exact confirm phrase; returns `moved_bytes` (planned size applied) and `freed_bytes` (actual `df` delta). Git checkouts are bundled to `<state_dir>/git-bundles/` before removal. Trash summaries note that space frees only after emptying Trash. Permanent `delete` results include `snapshot_followup` (see below). |
| `delete_local_snapshot` | `--allow-delete` and `--allow-snapshot-delete` | Delete one `com.apple.TimeMachine.*` snapshot via plan; refuses `com.apple.os.update*` and more than one snapshot per apply |
| `plan_move_archive` | `--allow-delete`, write roots | Plan a verified copy or zstd archive; skips secret filenames; mint `plan_token` |
| `apply_move_archive` | same | Apply after `confirm: true`; SHA-256 verify; never copies secrets; source removal keeps skipped secret files |

Destructive tools set `destructiveHint: true`. `apply_cleanup` and `delete_local_snapshot` expect approval cards in clients such as Grok Bot.

Structured results use `structuredContent` plus a short **human summary** string (sizes in GB, one line per item) suitable for cards or assistant relay.

### Policy file

Cleanup policy is read-only input. Load order:

1. `--policy-file PATH` if given
2. otherwise `<state_dir>/policy.json` when that file exists
3. otherwise built-in safe defaults

See [policy.example.json](policy.example.json) for the JSON schema. Fields:

- `protected_paths` — never proposed as removable and refused by `plan_cleanup` / `apply_cleanup`
- `excluded_scan_paths` — MCP scans never open these prefixes
- `protected_snapshot_prefixes` — `delete_local_snapshot` refuses matching names
- `user_decisions` — `keep` / `skip` rules (`path_prefix`, optional `file_ext` / `pattern`, `reason`)
- `other_bots` — other agents' folders (`name`, `path_prefix`)
- `owner_rules` — attribution rules (`pattern_type`: `prefix`, `contains`, or `child_of`)

When no policy file exists, defaults still protect:

- snapshot names starting with `com.apple.os.update`
- `~/Library/Containers`
- `~/Library/Group Containers`
- `~/Library/Developer/CoreSimulator`

A custom file is merged with those defaults, so the built-in protections stay in force. `cleanup_candidates` and `reclaim_estimate` skip or flag `protected_paths`, matching `user_decisions`, and `other_bots`. `plan_cleanup` / `apply_cleanup` refuse those paths. `disk_report.proposed_cleanups` uses the same filter and reports `policy_skipped_count` / `policy_skipped_items`.

### Owner attribution

Each scanned path is attributed with configurable `owner_rules`. Built-in rules cover `/Volumes/BotScratch/<child>`, `~/Documents/GitHub/<repo>`, OrbStack, and Docker. `largest_entries` returns `owner` on each row plus a `by_owner` summary (`owner`, `total_bytes`, `entry_count`). `changes_since` returns `owner_deltas` (`owner`, `delta_bytes`, `before_bytes`, `after_bytes`) ranked by absolute growth. `disk_report` reuses the same attribution for `top_space_users` and `by_owner`.

### explain_disk_usage (df vs du)

`explain_disk_usage` is read-only. It compares volume `df` (`df_total_bytes`, `df_free_bytes`, `df_used_bytes`) with a live scan (`live_scanned_bytes`). On macOS it also reads `diskutil` / `tmutil` without writing:

- `purgeable_bytes` from diskutil capacity keys
- `local_snapshots` (`count`, `names`, `estimated_snapshot_held_bytes`)
- `unaccounted_gap_bytes` = `df_used - live_scanned - purgeable` (floored at 0)
- `snapshot_growth_alert` / `alert_reason` when the unaccounted gap grew faster than live files since the previous persisted `df-du-history.json` record for that path

On Linux the tmutil/diskutil fields stay empty or zero; the live-scan vs `df` comparison still runs.

### Git worktrees and bundle backups

`audit_git_worktrees` walks granted roots (or an explicit `path` / `roots` list) and reports each checkout: `is_worktree`, `is_dirty`, `unpushed_commits`, `is_merged`, `symlink_dependencies`, `size_bytes`, `owner`, and `safe_to_clean_hint`. It never fetches, pulls, pushes, or prunes.

When `plan_cleanup` accepts a git checkout, the plan item sets `requires_git_bundle` and a `backup_bundle_path` under `<state_dir>/git-bundles/`. `apply_cleanup` creates that `.bundle` (`git bundle create … HEAD`) **before** trashing or deleting the tree, and returns `backup_bundle_paths`. Dirty worktrees are refused at plan time.

### plan_move_archive and apply_move_archive

Both tools require `--allow-delete` and write roots (same gate as cleanup plans). `plan_move_archive` takes `source_path`, `target_dir`, optional `compress` (`none` or `zstd`), `remove_source`, and `verify_sha256` (default true). It skips secret filenames (`.env`, `*.key`, `*.pem`, SSH keys, names containing `secret` / `credentials`) and returns `skipped_secrets`, a short-lived `plan_token`, and `unencrypted_target_warning` when the target volume is not confirmed encrypted.

`apply_move_archive` runs only after `confirm: true`. It copies or archives **non-secret** files, verifies SHA-256 when requested, and never copies skipped secrets. If `remove_source` is true and secrets were skipped, the source directory is retained (`source_retained_due_to_secrets: true`) so those files are not destroyed. zstd archives land as `.tar.zst` plus a `.sha256` sidecar.

### disk_report (morning check)

`disk_report` is a single read-only call for a morning disk check. Input: `{ path, threshold_gb?, limit?, mode?, refresh? }`. Defaults: `threshold_gb` **50**, `limit` **10**. Thresholds use **GiB** (`threshold_bytes = threshold_gb * 1024^3`). `below_threshold` is `free_bytes < threshold_bytes`.

The payload includes:

- `path`, `scanned_at_unix`, `from_cache`, `mode_used`
- `free_bytes`, `total_bytes`, `used_bytes`, `threshold_gb`, `threshold_bytes`, `below_threshold`
- `top_space_users` (`path`, `name`, `bytes`, `owner`) and `by_owner`
- `changes_since_last_report` (`has_previous`, `previous_scanned_at_unix`, `total_delta_bytes`, `owner_deltas`) computed from the previous persisted summary
- `df_vs_du` compact fields from `explain_disk_usage`, plus `eligible_snapshots` (non-protected local Time Machine names)
- `proposed_cleanups` (`path`, `category`, `bytes`, `owner`, `reason`) plus `policy_skipped_count` / `policy_skipped_items`
- `snapshot_followup` when non-protected `com.apple.TimeMachine.*` local snapshots exist

After each successful call, Leech writes `<state_dir>/last-disk-report.json` so the next call on the same path can report changes. Pass `refresh: true` if the tree changed since the cached scan. The human summary covers free space vs threshold, alert status, top owners, the last-report delta, reclaimable total, and a snapshot follow-up when eligible local Time Machine snapshots exist.

### Snapshot follow-up after permanent delete

On APFS, a permanent `apply_cleanup` (`method: "delete"`) does not always return space to `df` while a local Time Machine snapshot still holds the deleted blocks. Leech records the earliest modification time of the planned items **before** deletion, then (read-only, via `tmutil listlocalsnapshots`) proposes snapshots that likely still hold that data:

- `com.apple.os.update*` and any name matching `protected_snapshot_prefixes` are **never** proposed
- Time Machine snapshot names (`com.apple.TimeMachine.YYYY-MM-DD-HHMMSS.local`) are parsed to unix seconds; a snapshot is selected when its timestamp is **after** the deleted items' earliest mtime and **at or before** the deletion time
- If a Time Machine snapshot timestamp cannot be parsed, it is included conservatively when it is `com.apple.TimeMachine.*` and not protected
- `plan_cleanup` with `method: "delete"` mentions this follow-up in the human summary
- Successful permanent `apply_cleanup` returns structured `snapshot_followup`: `{ snapshots, excluded_protected_count, hint, one_at_a_time: true, requires_allow_snapshot_delete: true }`. The hint states that APFS space is freed only after deleting holding local Time Machine snapshots **one at a time** (never `thinlocalsnapshots`), gated behind `--allow-snapshot-delete` and the plan/confirm flow, one snapshot per apply
- Trash (`method: "trash"`) does not propose snapshot deletion
- `disk_report` offers the same follow-up whenever non-protected local Time Machine snapshots exist
- `delete_local_snapshot` stays behind `--allow-snapshot-delete` and plan/confirm, accepts only one snapshot per apply, never batches, never uses `thinlocalsnapshots`, and always refuses `com.apple.os.update`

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
| `mcp_git_audit.blood` | Git worktree audit and cleanup bundle backups |
| `mcp_archive.blood` | Verified move/archive plans, secret skipping, SHA-256 |
| `mcp_disk_report.blood` | Morning-check `disk_report` payload and last-report persistence |

Build with Blood (`blood build` / `blood test`). The `leech` binary must be on `PATH` for MCP configs.

### Acceptance suite (run after every MCP fix)

From the repo root, with `blood` on `PATH`:

```sh
chmod +x tools/macos-mcp-acceptance.sh
tools/macos-mcp-acceptance.sh
```

With no argument, the script uses a temp workdir. On macOS it defaults the large read root to `~/Library/Caches`; on Linux CI it builds a sparse tree and may pass `--cache-max-bytes` so cache behavior is exercised without your machine paths.

The script runs `blood test`, `blood build -o leech`, asserts `blood` did not rewrite `package.lock` / `package.blood`, then stdio and HTTP MCP checks (gated cleanup, cache subpaths, summaries, `list_snapshots` with `{}`, bearer auth, incremental scans, and on macOS tmutil parity for `list_local_snapshots`). PR3 adds checks 13–18: policy enforcement, owner attribution, `explain_disk_usage`, `audit_git_worktrees` plus bundle backup, verified move/archive, and `disk_report`. macOS-only tmutil/diskutil assertions are skipped on Linux. It never calls `delete_local_snapshot`.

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