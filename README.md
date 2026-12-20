# AIO MCP — Local MCP Gateway, Aggregator & Manager for macOS

**One MCP server for all your MCP servers — local-first, 131 tools, native SwiftUI manager.**

AIO MCP is a local-first MCP gateway, MCP proxy, MCP aggregator and MCP hub for macOS. It runs every MCP server you already use behind one Unix-socket endpoint, merges their tools (131 with this repo's default upstream set), and exposes them to Claude, Cursor, Trae, Qoder, WorkBuddy and any other MCP client. Unlike cloud MCP gateways or Go-based all-in-one servers, AIO MCP keeps credentials on-device (macOS Keychain), applies per-upstream queue policies and mutex groups, and ships a native SwiftUI MCP manager with liquid-glass UI, OAuth 2.1 + PKCE, structured JSONL logs, and live tool inventory — all in one place.

## Demo

![AIO MCP manager: upstream queue policy, enable switch and per-tool concurrency](docs/screenshots/aio-manager.png)

[![30-second 4K promo](promo/social-preview.png)](https://github.com/zot2233/aio-mcp-server/releases/download/v0.1.0/aio-promo-4k.mp4)

▶ 点击封面观看 30 秒 4K 竖屏宣传片（字幕烧录）；轻版 1080×1920 见 [v0.1.0 release](https://github.com/zot2233/aio-mcp-server/releases/tag/v0.1.0)。

## Why

Most MCP clients want their own server entries, their own credentials and their own copy of every tool. AIO MCP replaces that fan-out with a single MCP server. Your IDE talks to one local socket; the hub talks to all upstreams, applies per-upstream queueing, refreshes OAuth tokens, and keeps one failing server from taking down the rest.

## Features

- **MCP gateway / aggregator**: merges `tools/list` from every upstream; name conflicts get a stable prefix and a recorded mapping. The default install exposes **137 tools**: 94 upstream, 39 process and 4 native (`aio_cancel`, `aio_task_status`, `aio_task_result`, `aio_queue_stats`). Every discovery is snapshotted to `tool_manifest.json` next to the config, so `tools/list` stays complete while upstreams are still starting after a hub restart (until each upstream is ready its tools are listed with `_meta.upstream_ready=false`, and calls answer `UPSTREAM_NOT_READY`, retryable).
- **MCP proxy with queue policies**: per-upstream `off`, `fifo` or `limit` with configurable concurrency, timeout and priority.
- **Local-first auth**: IDE connects over a Unix domain socket (directory `700`, socket `600`, kernel peer-uid check). No token in IDE config.
- **OAuth 2.1 + PKCE**: the hub is the OAuth client. Authorization-code with loopback callback, refresh tokens in the macOS Keychain, automatic refresh before expiry.
- **Credential refs, not plaintext**: business code only sees refs; every operation re-resolves the secret, so rotating a key takes effect on the next call without a restart.
- **Transports**: upstream `stdio`, `sse`, `streamable-http`; downstream stdio shim, HTTP (streamable-http and SSE) with Bearer auth and `WWW-Authenticate` challenges.
- **Failure isolation**: a broken upstream is marked red; other upstreams keep serving.
- **GUI**: native SwiftUI manager using the official macOS 27 `glassEffect` liquid glass API (no material fallback). Manage enable/disable, tools, queue policy, logs and OAuth state.
- **Headless**: the server runs under launchd; the GUI is only a control panel and can be closed at any time.

## Install

Requirements: macOS 27+, Python 3.11+, Xcode 27 for the GUI.

```sh
git clone https://github.com/zot2233/aio-mcp-server.git
cd aio-mcp-server
python3 -m venv .venv
.venv/bin/pip install -e .
mkdir -p ~/.config/aisandbox/aio-mcp
cp upstreams.json process_tools.json ~/.config/aisandbox/aio-mcp/
```

## Run

```sh
# headless server
python3 server.py --config ~/.config/aisandbox/aio-mcp/upstreams.json \
  --socket ~/.config/aisandbox/aio-mcp/server.sock

# or install/update the launchd service under the current user
./deploy.sh
```

`deploy.sh` backs up the previous deployed files to `~/.Trash`, copies the hub modules and configuration, and restarts `com.aisandbox.aio-mcp`. The launch agent keeps the server alive across crashes and logins.

GitHub is the first example upstream in `upstreams.json`. Its default command is `github-mcp-server` on `PATH`; install the official GitHub MCP server binary before starting it. The config contains no token. On a new machine, open GitHub in the AIO manager and authorize it, or set `GITHUB_PERSONAL_ACCESS_TOKEN` in the upstream environment. If the binary is installed outside `PATH`, change `command` to its absolute path. Other upstreams are optional local examples; disable or remove the ones whose programs and paths do not exist.

The default socket is `~/.config/aisandbox/aio-mcp/server.sock`. The directory is created with mode `700`, the socket with mode `600`.

### Connect an MCP client (recommended)

Point the client at the stdio shim; it forwards to the local socket:

```json
{
  "mcpServers": {
    "all-in-one-mcp": {
      "command": "/absolute/path/to/shim.py",
      "args": []
    }
  }
}
```

`shim.py` resolves the socket from `AIO_MCP_SOCK` or the default path. No token is required on this path.

### HTTP transport (optional)

Enable in `upstreams.json`:

```json
"http": {
  "enabled": true,
  "host": "127.0.0.1",
  "port": 8787,
  "token_ref": "keychain://aio-mcp/http-token"
}
```

Store the token in the Keychain once (value is never read from config):

```sh
security add-generic-password -U -a http-token -s aio-mcp -w
```

Requests without a valid `Authorization: Bearer ...` get `401` with `WWW-Authenticate: Bearer realm="aio-mcp"`. Correct tokens get `200`. `token_ref` may also be `env:AIO_MCP_TOKEN` for ephemeral setups.

## Queue policies

Each upstream has a `queue` block:

```json
"queue": { "mode": "fifo", "max_concurrency": 1, "timeout_sec": 60, "priority": 3 }
```

| Mode | Behavior | Typical use |
| --- | --- | --- |
| `off` | Direct dispatch, no queue | independent read-only calls |
| `fifo` | Strictly serial per upstream | stateful or read/write mixed servers |
| `limit` | At most N concurrent | stateless queries that tolerate parallelism |

Defaults in this repo: mixed read/write upstreams (`desktop-commander`, `motrix`, `sop-minimal-fix`, `github`) use `fifo`; the exclusive GUI upstreams (`title-refresh`, `kimi-cu-browser`) use `fifo` with `priority: 1`; the pure search upstream (`everything-search`) uses `limit` with `max_concurrency: 4` and `priority: 5`; process tools use `process_concurrency: 4`.

Priority semantics (2026-12-06, aligned with the implementation): `priority` is a **consecutive integer from 1 to 5** — **a smaller number means higher priority** — the wait list is sorted by `(priority, enqueued)` ascending, so `1` is dispatched before `5`. Legacy `10/20/.../100` configs are mapped proportionally onto `1..5` at load time, preserving their relative order. Priority also applies **across upstreams**, so it overrides global FIFO: among jobs that are already waiting, a later request carrying a smaller priority number is dispatched before an earlier one. The GUI-exclusive upstreams (`title-refresh`, `kimi-cu-browser`, priority 1) therefore run *ahead of* the read-only search upstream (`everything-search`, priority 5), not behind it.

Priority only arbitrates among **queued** jobs. If a free slot is available, a request starts as soon as it arrives, whatever its priority — priority never delays a job that could start right away, and it never reorders requests that never queued together.

There is a **global concurrency cap** and **no queue-length cap**. The cap lives in `limits.global.max_concurrency` (default and repo value `8`) and bounds the number of jobs the hub runs at once across all upstreams and the process pool; a per-upstream `max_concurrency` above the global cap is clamped down to it. There is no limit on how many jobs may wait in a queue. A `limit` value applies to that upstream only, but the global cap still applies to it.

Measured latency (5 calls each, single client) and queue stress (8 concurrent 0.4 s calls against a local mock):

| Upstream / mode | p50 | p95 | Observed max concurrency |
| --- | --- | --- | --- |
| github | 0.69 s | 1.58 s | fifo → 1 |
| everything-search | 0.05 s | 0.24 s | limit 4 → 4 |
| desktop-commander | 0.01 s | 0.03 s | fifo → 1 |
| `off` mock | 0.41 s total | — | 8 |
| `fifo` mock | 3.27 s total | — | 1 |
| `limit 2` mock | 1.63 s total | — | 2 |
| `limit 4` mock | 0.82 s total | — | 4 |

`limit 1` behaves identically to `fifo` (max concurrency 1). Stateful or rate-limited servers stay serial even when their latency is low; only stateless query servers get `limit`.

Progress notifications include `mode`, `position`, `eta_sec` (sliding p50), `eta_p95_sec` and `cancellable`. Queued jobs can be cancelled with `aio_cancel`; `aio_task_status` and `aio_queue_stats` expose state and latency quantiles.

## OAuth

Upstreams that support OAuth declare:

```json
"oauth": {
  "authorize_url": "https://provider.example/authorize",
  "token_url": "https://provider.example/token",
  "client_id": "...",
  "scopes": ["read", "write"],
  "redirect_uri": "http://127.0.0.1:8765/callback"
}
```

The hub generates a PKCE verifier and state, opens the authorization URL, receives the code on the loopback callback, and stores access/refresh tokens in the Keychain. Expiring tokens are refreshed automatically. The GUI shows `authorized`, `expiring` or `needs_reauth`, plus remaining lifetime, and never displays token values.

The default GitHub example uses the official `github-mcp-server` stdio binary and the OAuth block shown in `upstreams.json`. Replace the example OAuth app credentials with your own GitHub OAuth app if you distribute the config to other users. A personal access token can be supplied through `GITHUB_PERSONAL_ACCESS_TOKEN` instead. The separate `gh_run` process tool uses the local `gh` CLI and its own login.

## Trust boundary and lifecycle decisions

- The Unix management socket is mode `0600` and the server checks `getpeereid`. Only processes running as the same macOS user can connect. This is a local same-user trust boundary, not per-user roles. Any same-user process that can open the socket can still call `admin/*`; a separate admin token or consent prompt is not implemented.
- Audit logs record `actor=uid:<peer uid>` for Unix-socket `admin/*` calls. `admin/*` write methods (and `admin/http_token_copy`) are Unix-socket only: over HTTP only a read-only whitelist (`admin/status`, `admin/tools`, `admin/logs`, `admin/info`, `admin/oauth_status`, …) is reachable, because HTTP has no peer uid and a shared Bearer cannot attribute an operator. Request parameters such as `actor` and the MCP `clientInfo.name` field are labels, not authentication.
- HTTP uses one shared Bearer token. It does not identify individual callers. HTTP client labels are not forwarded upstream as verified identity. Unix-socket client labels can be forwarded only when `forward_client_identity` is enabled for that upstream. The current configuration enables it only for `session-hub`.
- Per-caller tool authorization is not implemented. Ticket ownership is coarse: a ticket is bound to its creating transport owner (Unix peer uid, or the HTTP bearer tenant), and `aio_task_status` / `aio_task_result` / `aio_cancel` reject a ticket created by another uid and audit the rejection as `ticket_miss`. Tickets are 52-bit random values, so they cannot be enumerated. Do not expose the HTTP listener beyond loopback without adding a real multi-caller authorization model.
- `start_once()` never clears `stopping`. Only `resume()` clears it. Start attempts for one upstream are serialized and carry a lifecycle generation. `stop()` or `resume()` during startup invalidates the old attempt and kills the process it started.
- A late upstream error received around a timeout finishes the job as `error`. A late successful response finishes it as `done`. If no late response has arrived, the job remains `timeout_pending` and can be fetched later with `aio_task_result`.

## GUI

```sh
./build_gui.sh
open build/AIOMCPManager.app
```

Bundle version is generated, not hand-written: `build_gui.sh` reads `VERSION` from `server.py` and injects
`CFBundleShortVersionString` (same string) and `CFBundleVersion` (`major*10000+minor*100+patch`) into the built
`Info.plist`; `gui/Info.plist` is only a template with placeholders and is asserted at build time. Bump `server.py`
only — `pyproject.toml` mirrors that version and a test asserts the two stay equal.

The GUI uses the official `glassEffect` API from the macOS 27 SDK. Features: upstream list and status, grouped tool inventory, queue mode/concurrency editor, enable/disable, log viewer, connection address and token copy (token goes to the clipboard without being rendered), OAuth authorize/re-authorize/revoke.

The GUI talks to the same Unix socket as the stdio shim and uses the `admin/*` JSON-RPC methods:

- `admin/status`, `admin/tools`, `admin/logs`, `admin/info`
- `admin/set_queue`, `admin/set_enabled` (changes persist to `upstreams.json`)
- `admin/set_tool_enabled`, `admin/set_tool_limit` (per-tool switch and concurrency limit; persisted)
- `admin/oauth_status`, `admin/oauth_begin`, `admin/oauth_revoke`
- `admin/http_token_copy` (same-uid socket only; never logged or displayed)

Close the GUI at any time; the launchd service keeps running. `AIO_MCP_SOCK` overrides the socket path for the hub, the shim and the GUI.

## Verified behavior

- Queue modes with 8 concurrent calls: `off` → max 8 in flight; `fifo` and `limit 1` → 1; `limit 2` → 2; `limit 4` → 4.
- HTTP transport: missing or wrong Bearer token → `401` with `WWW-Authenticate: Bearer realm="aio-mcp"`; correct token → `200` and tool list. Both downstream `/mcp` (streamable-http) and `/sse` + `/messages` (SSE) initialized, listed tools and completed a real `tools/call`.
- Upstream transports: `stdio`, `sse` and `streamable-http` each started, listed tools and completed a real `tools/call`.
- OAuth with a local provider: authorization, no-cache re-resolution, auto-refresh, refresh failure, no-refresh-token expiry, bad state and token-endpoint 500 all produced the expected state.
- Isolated three-round dry run against a mock upstream: read-only, writes confined to a temp root, invalid arguments, timeout and mid-call crash. Errors came back structured; other upstreams stayed usable; the crashed upstream recovered.
- `kill -9` on the launchd service: process respawned and the tool list returned to the full count.
- GUI: the built macOS 27 window rendered the glass panels, all 8 upstreams with live status, the selected upstream's 25 tools and its queue controls; toggling a tool, editing its concurrency limit and stepping a priority were each verified to write back to the running server (`admin/set_tool_enabled`, `admin/set_tool_limit`, `admin/set_queue`).

## Configuration paths and environment variables

Every path value in the shipped configuration is a placeholder you are expected to adjust for your
machine. They are expanded at read time, so `~` and `$VAR` both work:

- `upstreams.json` → `settings.log_dir`, and every upstream `command` / `args` entry
- `process_tools.json` → every tool's `executablePath`

`clients.json` is **not** part of the shipped configuration and is **not read by any code**
(`server.py`, `shim.py` and the GUI never open it). It is kept only as a human reference list of
where desktop MCP clients store their config; the code-side source of truth for client identity is
`gui/ClientCatalog.swift`. Editing `clients.json` changes no behavior — do not expect a path there
to be applied.

The defaults assume Homebrew under `/opt/homebrew` and self-installed CLIs under `~/.local/bin`,
`~/.local/node/bin` and `~/.zcode/preinstalled-tools`. If a binary lives elsewhere, point
`executablePath` at it — no code change is required. `upstreams.json` ships the upstreams that
were in use when this repo was published; delete the ones you do not run, or set `enabled: false`.

Optional environment variables:

```
AIO_MCP_SOCK             Unix socket path for the hub and every consumer (server.py, shim and GUI)
AIO_SOCK                 legacy alias of AIO_MCP_SOCK (server.py only, deprecated: use AIO_MCP_SOCK)
AIO_MCP_TOKEN            ephemeral HTTP bearer token, used with token_ref: env:AIO_MCP_TOKEN
AIO_MCP_HTTP_TOKEN_REF   override the credential ref for the HTTP transport token
AIO_MCP_LOG_DIR          log directory for the acceptance harness (accept.py) and the GUI
AIO_SHIM_PATH            shim.py used by the acceptance harness
AIO_SERVER_PATH          server.py used by the acceptance harness
KIMI_CU_APP_RUNTIME      KimiCU app runtime directory (vendor/kimi_cu_mcp_wrapper.py)
KIMI_CU_MCP_BINARY       KimiCU MCP binary (vendor/kimi_cu_mcp_wrapper.py)
```

No credential is ever stored in these files: `upstreams.json` only carries refs such as
`keychain://aio-mcp/http-token` or `env:AIO_MCP_TOKEN`, and the value is resolved on demand
(the HTTP bearer token is cached for at most 60s by default, configurable via
`settings.http_token_cache_sec`).

## Layout

- `server.py` — hub daemon, queue scheduler, tool aggregation, admin RPC.
- `shim.py` — stdio-to-Unix-socket bridge for MCP clients.
- `http_transport.py` — downstream HTTP/SSE server and upstream sse/streamable-http client.
- `auth.py` — credential refs, Keychain records, OAuth state machine.
- `gui/` — SwiftUI manager.
- `upstreams.json`, `process_tools.json` — configuration and CLI tool manifest.

## License

MIT. See [LICENSE](LICENSE).
