#!/usr/bin/env bash
# Build master-mcp, wrap it in ~/Applications/MasterMCP.app, grant Calendars and
# Reminders access, and run it as a LaunchAgent on 127.0.0.1:$MASTER_MCP_PORT.
# Safe to re-run after pulling changes.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
LABEL="local.mastermcp.server"
APP="$HOME/Applications/MasterMCP.app"
BIN_IN_APP="$APP/Contents/MacOS/master-mcp"
PLIST="$HOME/Library/LaunchAgents/$LABEL.plist"
LOG="$HOME/Library/Logs/master-mcp.log"
CONF_DIR="$HOME/.config/master-mcp"
TOKEN_FILE="$CONF_DIR/token"
PORT="${MASTER_MCP_PORT:-8765}"
# Set CODESIGN_IDENTITY to a real certificate (e.g. "Apple Development: ...") so
# permission grants survive rebuilds. Ad-hoc ("-") works, but macOS may ask again
# after each rebuild.
SIGN_ID="${CODESIGN_IDENTITY:--}"
GUI="gui/$(id -u)"

echo "==> Building (release)"
cd "$ROOT"
swift build -c release
BUILT="$(swift build -c release --show-bin-path)/master-mcp"

echo "==> Stopping any running instance"
launchctl bootout "$GUI/$LABEL" 2>/dev/null || true

echo "==> Creating $APP"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS"
cp "$BUILT" "$BIN_IN_APP"
cp "$ROOT/packaging/Info.plist" "$APP/Contents/Info.plist"
codesign --force --sign "$SIGN_ID" "$APP"

echo "==> Token"
mkdir -p "$CONF_DIR"
chmod 700 "$CONF_DIR"
if [ ! -s "$TOKEN_FILE" ]; then
  openssl rand -hex 32 > "$TOKEN_FILE"
  echo "    created $TOKEN_FILE"
else
  echo "    keeping existing $TOKEN_FILE"
fi
chmod 600 "$TOKEN_FILE"

echo "==> Requesting Calendars + Reminders access (approve the prompts if they appear)"
AUTH_LOG="$(mktemp -t master-mcp-auth)"
# Launch through LaunchServices so the prompt is attributed to MasterMCP, not Terminal.
open -W --stdout "$AUTH_LOG" --stderr "$AUTH_LOG" "$APP" --args authorize || true
sed 's/^/    /' "$AUTH_LOG"
if ! grep -q "calendars: granted" "$AUTH_LOG" || ! grep -q "reminders: granted" "$AUTH_LOG"; then
  echo "    !! Access not fully granted. Open System Settings > Privacy & Security >"
  echo "    !! Calendars and Reminders, turn on MasterMCP, then re-run this script."
fi
rm -f "$AUTH_LOG"

echo "==> Installing LaunchAgent $PLIST"
mkdir -p "$HOME/Library/LaunchAgents" "$(dirname "$LOG")"
sed -e "s|__BIN__|$BIN_IN_APP|g" -e "s|__LOG__|$LOG|g" -e "s|__PORT__|$PORT|g" \
  "$ROOT/packaging/launchagent.plist" > "$PLIST"
launchctl bootstrap "$GUI" "$PLIST"

echo "==> Waiting for the server"
for _ in 1 2 3 4 5 6 7 8 9 10; do
  if curl -fsS "http://127.0.0.1:$PORT/healthz" >/dev/null 2>&1; then break; fi
  sleep 1
done
if curl -fsS "http://127.0.0.1:$PORT/healthz" >/dev/null 2>&1; then
  echo "    up on http://127.0.0.1:$PORT"
else
  echo "    !! not responding; see $LOG"
  exit 1
fi

cat <<EOF

Done.
  Local endpoint : http://127.0.0.1:$PORT/mcp/$(cat "$TOKEN_FILE")
  Logs           : $LOG
  Smoke test     : $ROOT/scripts/smoke-test.sh

Once your Cloudflare Tunnel is up, the connector URL for Claude is:
  https://<your-hostname>/mcp/$(cat "$TOKEN_FILE")
Treat that URL like a password.
EOF
