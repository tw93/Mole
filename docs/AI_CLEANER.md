# Mole AI Cleaner (`mo ai`)

`mo ai` audits and safely cleans caches, logs, orphaned temporary files, conversation databases, AI memory, and zombie background processes across local AI IDEs, desktop apps, and coding agents.

It runs natively on **macOS, Linux, and Windows** as a single Go binary (`cmd/ai`, built to `bin/ai-go` and dispatched through `mo ai`), with both an interactive Bubble Tea TUI and a built-in stdio MCP server (`mo ai mcp`).

## Supported Targets

The default declarative ruleset is embedded in `cmd/ai/registry.yaml` and covers:

- **Antigravity & Gemini** (`antigravity`) — Electron/GPU caches, marketplace caches, rotated logs (skips today's active log), crash dumps, closed conversations/brain/annotations (excludes active UUIDs), `history.jsonl` truncation, `implicit/` memory, stale `agy --hub`.
- **Claude Code & Desktop** (`claude`) — CLI/desktop caches, telemetry, paste-cache, shell-snapshots, replaceable plugin catalog caches, session JSONL/file-history/backups, `history.jsonl` truncation, Tier 3 `MEMORY.md`.
- **OpenCode** (`opencode`) — Logs, tool-output, cache (preserves `~/.cache/opencode/bin/`), lock-checked `opencode.db*`, snapshots, `prompt-history.jsonl` truncation, stale `opencode serve` / `opencode-pty` daemons and `.bun-*` temp libs.
- **Trae CN & Global** (`trae-cn`) — Electron/partition caches, WebStorage, Crashpad, `.trae-cn` caches, lock-checked `ModularData/ai-agent/database.db*`, attachments/screenshots, Tier 3 `memory/` and `work/` scratch spaces.
- **DeepSeek Harness** (`deepseek`) — Desktop caches, Computer Use caches, ShipIt temp folders, `.dsh.backup-*`, sessions/attachments, `composer_history.txt` truncation, zombie ShipIt process cleanup.
- **WorkBuddy** (`workbuddy`) — Telemetry/WebKit/HTTP caches and explicit `~/WorkBuddy/*/output/cache-backup-*` folders only (strictly preserves sibling user documents).
- **Codex Desktop & CLI** (`codex`) — Electron/partition caches, CLI logs/sessions, `history.jsonl` truncation.
- **System & Sandbox Temp** (`tmp`) — Unused `.sboxcache_*`, `.vmlib_*`, `mcp.log`, dead PID-suffixed IPC sockets (`zeb_def_ipc_<pid>` verified via liveness check), and stale sandbox temp directories.

## Safety Tiers

| Tier | Label | Default | Scope |
| :---: | :--- | :---: | :--- |
| **1** | `cache` | Yes | Regenerable caches, GPU/Dawn caches, old logs, crash dumps, dead IPC sockets, stale sandbox temp files |
| **2** | `sessions` | Opt-in | Closed conversation DBs, brain/attachments/screenshots, prompt history truncation, old migration/cache backups |
| **3** | `memory` | Opt-in | Cross-session AI memory (`MEMORY.md`, `implicit/`, `memory/`), agent scratch workspaces (`~/.trae-cn/work/`), zombie daemon RAM cleanup |

## Core Safety Guardrails

1. **Ancestor Process Self-Preservation**: Walks `PPID` from `mo ai` up to `PID 1`. If an AI IDE (for example Antigravity or Trae CN) is hosting the current terminal, `mo ai` refuses to quit it and marks its locked files `SKIPPED (hosting current terminal)`.
2. **Open File & SQLite Lock Detection**: Inspects open handles (`lsof` on macOS, `/proc/<pid>/fd` on Linux, exclusive `CreateFile` share-mode probe on Windows) before touching SQLite databases (`.db`, `.db-wal`, `.db-shm`) and preserves active conversation UUIDs.
3. **Dead Socket & Zombie Process Verification**: Deletes PID-suffixed IPC sockets (`zeb_def_ipc_<pid>`) only when the PID no longer exists. Never touches protected sockets (`.s.PGSQL.*`, `mysql.sock`, `com.apple.launchd.*`, `com.google.Keystone`, `powerlog`) or root-owned temp entries.
4. **User Document Protection**: Refuses top-level `~/WorkBuddy` removal and blocks deleting files or folders containing `.docx`, `.pdf`, `.md`, `.xlsx`, `.pptx`, or source code inside mixed workspaces.
5. **Strict Never-Delete Allowlist**: Permanently protects OAuth/JWT tokens, cookies, `Local Storage`, `settings.json`, `mcp_config.json`, `opencode.json`, `user_rules.md`, `Preferences`, `bin/`, `plugin_bin/`, `extensions/`, `skills/`, `commands/`, `agents/`, `hooks/`, `mcps/`, `dsh-runtimes/`, and installed `plugins/` (allowing only `.tmp` and replaceable catalog JSON caches).
6. **Two-Phase Signed Plan Token**: Destructive MCP execution requires a short-lived HMAC-signed `plan_id` (5-minute TTL, single-use) from `scan_ai_storage` or `create_cleanup_plan` plus `confirm: true`, and re-runs all safety and lock checks at the deletion sink.

## Cross-OS Path Resolution

Registry path variables resolve automatically per operating system:

| Variable | macOS (`darwin`) | Linux (`linux`) | Windows (`windows`) |
| :--- | :--- | :--- | :--- |
| `$APP_SUPPORT` | `~/Library/Application Support` | `$XDG_CONFIG_HOME` (`~/.config`) | `%APPDATA%` |
| `$LOCAL_APP_DATA` | `~/Library/Caches` | `$XDG_CACHE_HOME` (`~/.cache`) | `%LOCALAPPDATA%` |
| `$DATA_DIR` | `~/.local/share` | `$XDG_DATA_HOME` (`~/.local/share`) | `%LOCALAPPDATA%` |
| `$STATE_DIR` | `~/.local/state` | `$XDG_STATE_HOME` (`~/.local/state`) | `%LOCALAPPDATA%` |
| `$DARWIN_C` | `getconf DARWIN_USER_CACHE_DIR` | `$XDG_CACHE_HOME` | `%LOCALAPPDATA%\Temp` |
| `$DARWIN_T` | `getconf DARWIN_USER_TEMP_DIR` | `$TMPDIR` | `%TEMP%` |
| `$SYS_TMP` | `/private/tmp` | `/tmp` | `%TEMP%` |

Build binaries for all supported operating systems with:

```bash
make build          # Local architecture (bin/ai-go)
make build-ai-all   # darwin/linux/windows (amd64 & arm64)
```

## CLI Usage

```bash
# Interactive TUI multi-select checklist
mo ai

# Read-only audit (human table or JSON)
mo ai scan
mo ai scan --tier 1,2 --deep --json

# Safe Tier 1 cleanup preview or execution
mo ai clean --tier 1 --dry-run
mo ai clean --tier 1 --yes

# Targeted Tier 1+2 cleanup with graceful quit of locked non-ancestor apps
mo ai clean --apps antigravity,claude,opencode,trae-cn,deepseek,workbuddy,codex,tmp \
  --tier 1,2 --quit-locked --dry-run

# Inspect AI process RAM and stop verified zombie/stale daemons
mo ai ram
mo ai ram --kill-zombies --dry-run

# Discover large unregistered dotfiles and caches (TCC-safe depth-1 scan)
mo ai discover --min-size 50MB

# Run the stdio MCP server
mo ai mcp
```

Every cleanup run appends rows to Mole's shared `operations.log` (using `ai-dry-run` for previews and honoring `MO_NO_OPLOG=1`) and writes a rotating JSONL audit trail to `~/.local/state/mole/ai-audit.jsonl` (auto-rotated at 1 MB).

## Custom Rules (`~/.config/mole/ai-rules.yaml`)

Add new AI tools (such as Cursor, Windsurf, Qwen, or Hermes) without modifying code by creating `~/.config/mole/ai-rules.yaml` (or `~/.config/ai-cleaner/rules.yaml`):

```yaml
apps:
  - id: cursor
    name: "Cursor IDE"
    process_patterns:
      - "Cursor"
    quit_app_name: "Cursor"
    tier1_caches:
      - path: "$APP_SUPPORT/Cursor/{Cache,Code Cache,GPUCache}/*"
        category: "cache"
    preserve:
      - "$APP_SUPPORT/Cursor/User/settings.json"
```

## MCP Server (`mo ai mcp`)

`mo ai mcp` speaks JSON-RPC 2.0 over `stdio` and exposes:

- **Tools**:
  - `scan_ai_storage` (read-only)
  - `inspect_path` (read-only)
  - `list_ai_processes` (read-only)
  - `discover_unknown_bloat` (read-only)
  - `create_cleanup_plan` (read-only, returns signed `plan_id`)
  - `execute_cleanup_plan` (destructive, requires `plan_id` and `confirm: true`)
  - `stop_zombie_processes` (destructive, requires `confirm: true`, refuses ancestors)
- **Resources**:
  - `mole://ai/registry` — active merged registry YAML
  - `mole://ai/last-report` — latest scan or cleanup summary JSON

### Example `mcp_config.json`

Add this entry to Antigravity, Claude, OpenCode, or Trae MCP configuration:

```json
{
  "mcpServers": {
    "mole-ai": {
      "command": "mo",
      "args": ["ai", "mcp"]
    }
  }
}
```
