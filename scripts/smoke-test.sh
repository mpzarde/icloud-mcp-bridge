#!/usr/bin/env bash
# Talk MCP to the server: initialize, list tools, then call a few read-only tools.
# usage: scripts/smoke-test.sh [base-url]   (default http://127.0.0.1:8765)
set -euo pipefail
BASE="${1:-http://127.0.0.1:${ICLOUD_BRIDGE_PORT:-8765}}"
TOKEN="${ICLOUD_BRIDGE_TOKEN:-$(cat "$HOME/Library/Application Support/icloud-mcp-bridge/token")}"
URL="$BASE/mcp/$TOKEN"

rpc() {
  curl -fsS "$URL" \
    -H 'Content-Type: application/json' \
    -H 'Accept: application/json, text/event-stream' \
    -d "$1"
  echo
}

pretty() { if command -v jq >/dev/null; then jq "$@"; else cat; fi; }

echo "--- initialize"
rpc '{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-06-18","capabilities":{},"clientInfo":{"name":"smoke","version":"0"}}}' | pretty .
echo "--- tools/list (names)"
rpc '{"jsonrpc":"2.0","id":2,"method":"tools/list"}' | pretty -r '.result.tools[].name'
echo "--- bridge_status"
rpc '{"jsonrpc":"2.0","id":8,"method":"tools/call","params":{"name":"bridge_status","arguments":{}}}' | pretty '.result.structuredContent'
echo "--- get_current_time"
rpc '{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"get_current_time","arguments":{}}}' | pretty '.result.structuredContent'
echo "--- list_calendars"
rpc '{"jsonrpc":"2.0","id":4,"method":"tools/call","params":{"name":"list_calendars","arguments":{}}}' | pretty '.result.structuredContent // .result.content'
echo "--- list_reminder_lists"
rpc '{"jsonrpc":"2.0","id":5,"method":"tools/call","params":{"name":"list_reminder_lists","arguments":{}}}' | pretty '.result.structuredContent // .result.content'
TODAY="$(date +%F)"
WEEK="$(date -v+7d +%F 2>/dev/null || date -d '+7 days' +%F)"
echo "--- list_events $TODAY..$WEEK"
rpc "{\"jsonrpc\":\"2.0\",\"id\":6,\"method\":\"tools/call\",\"params\":{\"name\":\"list_events\",\"arguments\":{\"start\":\"$TODAY\",\"end\":\"$WEEK\",\"limit\":5}}}" | pretty '.result.structuredContent // .result.content'
echo "--- list_reminders (first 5 incomplete)"
rpc '{"jsonrpc":"2.0","id":7,"method":"tools/call","params":{"name":"list_reminders","arguments":{"limit":5}}}' | pretty '.result.structuredContent // .result.content'
