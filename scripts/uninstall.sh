#!/usr/bin/env bash
# Unregister the agent and delete the app. Keeps settings and tokens in
# ~/Library/Application Support/icloud-mcp-bridge (delete that folder to
# invalidate the connector URL) and the log in ~/Library/Logs.
set -euo pipefail
APP="${INSTALL_DIR:-/Applications}/iCloud MCP Bridge.app"
if [ -x "$APP/Contents/MacOS/iCloudBridge" ]; then
  "$APP/Contents/MacOS/iCloudBridge" --unregister || true
fi
launchctl bootout "gui/$(id -u)/local.icloudmcpbridge.agent" 2>/dev/null || true
pkill -x iCloudBridge 2>/dev/null || true
rm -rf "$APP"
echo "Removed. To also revoke permissions:"
echo "  tccutil reset Calendar local.icloudmcpbridge.app; tccutil reset Reminders local.icloudmcpbridge.app"
