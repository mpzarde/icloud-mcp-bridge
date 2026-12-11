#!/usr/bin/env bash
# Stop and remove the LaunchAgent and app bundle. Keeps the token in ~/.config/master-mcp
# (delete it yourself to invalidate the connector URL).
set -euo pipefail
LABEL="local.mastermcp.server"
launchctl bootout "gui/$(id -u)/$LABEL" 2>/dev/null || true
rm -f "$HOME/Library/LaunchAgents/$LABEL.plist"
rm -rf "$HOME/Applications/MasterMCP.app"
echo "Removed. To also revoke permissions: tccutil reset Calendar $LABEL; tccutil reset Reminders $LABEL"
