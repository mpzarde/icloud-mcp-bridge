# master-mcp

An MCP server that reads and writes **Calendar events and Reminders** on a Mac. Claude (for example Claude Duet, as a custom connector) reaches it over **Streamable HTTP** through a **Cloudflare Tunnel**.

It uses Apple's **EventKit**, so it sees every account synced to that Mac (iCloud, Google, Exchange…), including **iCloud Reminders**, which aren't available over CalDAV.

```
Claude (Duet) ──HTTPS──▶ Cloudflare ──tunnel──▶ cloudflared ──▶ 127.0.0.1:8765 master-mcp ──EventKit──▶ Calendar / Reminders
```

* One native Swift binary with no dependencies. It runs as a LaunchAgent inside `~/Applications/MasterMCP.app`, which gives macOS a proper app identity for the privacy prompts.
* It listens only on `127.0.0.1`. The only route in from outside is the tunnel.
* The endpoint is `/mcp/<64-hex-char secret>`, so **the URL is the password**. `/mcp` with `Authorization: Bearer <secret>` also works.
* It's stateless MCP: JSON responses only, no sessions, no SSE. It supports protocol versions 2025-06-18, 2025-03-26 and 2024-11-05.

## Tools

| Tool | What it does |
|---|---|
| `get_current_time` | Current time, weekday and time zone of the Mac |
| `list_calendars` | Event calendars: ids, account, writable, default |
| `list_events` | Events in a range (recurring events are expanded), optional calendar and text filters |
| `create_event` | Title, start/end or all-day, calendar, location, notes, url, alerts, recurrence |
| `update_event` | Any field. For recurring events, use `occurrence_start` + `span` (`this` or `future`) |
| `delete_event` | Same occurrence/span handling |
| `list_reminder_lists` | Reminders lists: ids, account, writable, default |
| `list_reminders` | Incomplete, completed or all. Filters: list, due range, completion range, text |
| `create_reminder` | Title, list, due date or date-time (an alert is added for timed ones), notes, priority, url, recurrence |
| `update_reminder` | Any field, including `completed: true` to check it off |
| `delete_reminder` | Permanent delete |

Calendars and lists can be referenced by id or by exact (unique) name. Dates are accepted as ISO 8601 with offset (`2026-12-11T14:00:00-05:00`), local time (`2026-12-11T14:00`, Mac time zone), or a bare date (`2026-12-11`).

## Requirements

* macOS 14 Sonoma or later. The newer EventKit "full access" APIs are used.
* Xcode or the Command Line Tools (`xcode-select --install`), for Swift 5.9+.
* `cloudflared` and a domain on Cloudflare, for remote access.

Pick **one** Mac to run it on (the M3 Ultra or the M5 mini). Ideally pick the one that's always on and signed into the iCloud account that holds your calendars and reminders. Running it on both does no harm, but each needs its own tunnel hostname.

## Install

```bash
git clone <this repo> ~/projects/master-mcp
cd ~/projects/master-mcp
./scripts/install.sh
```

The script:

1. Builds a release binary.
2. Creates `~/Applications/MasterMCP.app` and signs it ad-hoc.
3. Generates a secret token in `~/.config/master-mcp/token` (mode 600).
4. Launches the app once with `authorize`, which shows macOS's Calendars and Reminders prompts. **Click Allow for both.**
5. Installs and starts the LaunchAgent `local.mastermcp.server` (logs go to `~/Library/Logs/master-mcp.log`).
6. Prints the local endpoint.

Then check that it works:

```bash
./scripts/smoke-test.sh
```

### Permissions troubleshooting

* Check the status with `~/Applications/MasterMCP.app/Contents/MacOS/master-mcp status`.
* If no prompt appeared or you clicked Don't Allow, go to System Settings > Privacy & Security > Calendars (and Reminders) and turn on **MasterMCP**. Or reset and retry:
  ```bash
  tccutil reset Calendar local.mastermcp.server
  tccutil reset Reminders local.mastermcp.server
  open -W ~/Applications/MasterMCP.app --args authorize
  launchctl kickstart -k gui/$(id -u)/local.mastermcp.server
  ```
* With ad-hoc signing, macOS can treat each rebuild as a new app and ask again. If you have a signing certificate, keep the grant across rebuilds with `CODESIGN_IDENTITY="Apple Development: Your Name (TEAMID)" ./scripts/install.sh`.

## Expose it with a Cloudflare Tunnel

On the same Mac:

```bash
brew install cloudflared
cloudflared tunnel login                      # pick the domain
cloudflared tunnel create master-mcp          # prints a tunnel UUID
cloudflared tunnel route dns master-mcp mcp.example.com
```

Copy `packaging/cloudflared-config.example.yml` to `~/.cloudflared/config.yml`, fill in the UUID, credentials path and hostname, then:

```bash
cloudflared tunnel run master-mcp             # try it in the foreground first
sudo cloudflared service install              # then run it at boot
```

Test from anywhere:

```bash
./scripts/smoke-test.sh https://mcp.example.com
```

> For a quick throwaway test without a domain, run `cloudflared tunnel --url http://127.0.0.1:8765`. It gives a random `*.trycloudflare.com` URL that changes on each run.

If Cloudflare's **Bot Fight Mode** or WAF rules are on for the zone, they may block Claude's server-to-server requests. Add a skip rule for that hostname if connecting fails with 403s.

## Add it to Claude

In Claude, add a **custom connector** with the URL:

```
https://mcp.example.com/mcp/<contents of ~/.config/master-mcp/token>
```

Leave OAuth / client id empty. The server is "authless" from the connector's point of view, because the secret is in the URL.

To rotate the secret, run `openssl rand -hex 32 > ~/.config/master-mcp/token && launchctl kickstart -k gui/$(id -u)/local.mastermcp.server`, then update the connector URL.

## Development

```bash
swift build
# Running from Terminal: macOS attributes permissions to Terminal, not MasterMCP.
MASTER_MCP_TOKEN=$(cat ~/.config/master-mcp/token) .build/debug/master-mcp serve --port 8766
./scripts/smoke-test.sh http://127.0.0.1:8766
```

Layout:

* `Sources/MasterMCP/HTTPServer.swift`: minimal HTTP/1.1 on Network.framework
* `Sources/MasterMCP/MCPServer.swift`: JSON-RPC / MCP handling and auth
* `Sources/MasterMCP/Tools.swift`: tool schemas and dispatch
* `Sources/MasterMCP/EventKitStore.swift`: all Calendar and Reminders logic
* `scripts/`: install, uninstall, smoke test

## Uninstall

```bash
./scripts/uninstall.sh
```
