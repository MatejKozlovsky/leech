# Leech MCP adapter

Leech can expose its disk scanner to AI agents over the [Model Context Protocol](https://modelcontextprotocol.io/) (JSON-RPC 2.0 on stdio, newline-delimited messages). The adapter is read-only: it never deletes, trashes, or moves files. Any cleanup still requires explicit human action in the Leech app or shell.

## Running the server

```sh
leech mcp --headless --automation-read-root /path/to/home
```

Repeat `--automation-read-root DIR` for multiple grants. With **no** read roots, every scan-related tool refuses paths (same idea as [EffectCraft automation roots](https://github.com/storytold/effectcraft/blob/main/docs/mcp.md)).

Symlinks are resolved when checking paths; `..` components are rejected. Only paths that exist and lie under a granted root are scanned.

Copy [.mcp.json](../.mcp.json) into your project and adjust the read root.

## Tools

| Tool | Purpose |
| --- | --- |
| `agent_folders` | Returns `{ "read_roots": [...], "unrestricted": false }`. |
| `scan_path` | Full scan of `path`: byte totals, bloat estimate, file/node counts, denied/skipped folders, `scan_ms`, incomplete flag, cleanup/trash estimates (same heuristics as the app menu, not post-filter map totals). |
| `largest_entries` | After scanning `path`, largest child **folders** and/or **files** (`kind`: `folders`, `files`, or `both`; default `both`), with `limit` (default 20) and `min_bytes` (default 1 000 000). |
| `cleanup_candidates` | Items Leech classifies as rebuildable caches, build outputs, package caches, worktrees, etc. Supports the same **tier** indices as the UI: `min_size_tier` (0–4 → `MIN_BYTES`), `min_age_tier` (0–4 → `AGES` days), optional `categories` (kind labels such as `node_modules`, `Rust builds`), `query`, and `include_worktrees`. Each row includes `category`, `reason`, `removable` (false for inspect-only managed trees and worktrees), and `matched` (filter pass). |
| `volume_space` | Total and available bytes on the volume containing `path` (uses the same `statfs` / Win32 logic as the graphical app). |

Structured tool results are JSON objects in `structuredContent`. Failures set MCP `isError` with a short message (for example path outside roots).

## Client configuration

**Cursor** (`.cursor/mcp.json` or project `.mcp.json`):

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

**Claude Desktop** (`claude_desktop_config.json`):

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

Build Leech with Blood 0.0.25 (`blood build`) or install your package; the `leech` binary must be on `PATH`.

## Safety and follow-ups

- No `cleanup`, `trash`, or write tools are exposed. A future tool could queue the same Trash flow as the GUI, but only after deliberate human confirmation.
- macOS-only behaviors (menu bar summary, Metal UI, `getattrlistbulk` nuances) are unchanged; the MCP path uses the same scanner as `leech ROOT --time` on each platform.
- Windows scans report logical sizes; Linux may double-count reflinks; managed package stores (Nix, Flatpak, distro caches) appear as inspect-only where the desktop app does.

## Implementation

- `automation.blood` — read roots, path checks, scan helpers, JSON report types.
- `mcp_adapter.blood` — `mcp` / `mcp.stdio` session loop and tool dispatch.
- Depends on Blood `pkg/mcp` and `pkg/mcp/stdio` (pinned via `package.lock`).