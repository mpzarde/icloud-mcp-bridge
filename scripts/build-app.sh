#!/usr/bin/env bash
# Build "iCloud MCP Bridge.app" (the menu-bar app with the agent inside).
#
#   ./scripts/build-app.sh            # -> build/iCloud MCP Bridge.app
#   ./scripts/build-app.sh --install  # -> /Applications, then open it
#
# --install also stops the running agent so the new binary takes over, and
# removes the old master-mcp LaunchAgent (same port). The token is carried over.
#
# Signing: a real certificate (e.g. "Apple Development: Name (TEAMID)") keeps
# the Calendars/Reminders grants across rebuilds. The identity comes from, in
# order: $CODESIGN_IDENTITY, CODESIGN_IDENTITY in .env (gitignored), or a prompt
# listing your certificates, which can save the choice to .env. Without any of
# those it signs ad-hoc ("-"); macOS may then ask for permissions after each rebuild.
set -euo pipefail

NAME="iCloud MCP Bridge"
APP_BIN="iCloudBridge"
AGENT_BIN="bridge-agent"
APP_ID="local.icloudmcpbridge.app"
AGENT_LABEL="local.icloudmcpbridge.agent"
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
APP="$ROOT/build/$NAME.app"
INSTALL_DIR="${INSTALL_DIR:-/Applications}"
ENV_FILE="$ROOT/.env"
GUI="gui/$(id -u)"

cd "$ROOT"

# Reads KEY=value from .env without executing it.
env_value() {
  [ -f "$ENV_FILE" ] || return 0
  sed -n "s/^[[:space:]]*$1[[:space:]]*=[[:space:]]*//p" "$ENV_FILE" | tail -n 1 | sed -e 's/^"\(.*\)"$/\1/' -e "s/^'\(.*\)'$/\1/"
}

choose_identity() {
  local ids=() line
  while IFS= read -r line; do ids+=("$line"); done < <(
    security find-identity -v -p codesigning 2>/dev/null | sed -n 's/^ *[0-9]*) [0-9A-F]* "\(.*\)"$/\1/p'
  )
  if [ ${#ids[@]} -eq 0 ]; then
    echo "-"
    return
  fi
  {
    echo "Choose a signing certificate (keeps macOS permissions across rebuilds):"
    local i
    for i in "${!ids[@]}"; do echo "  $((i + 1))) ${ids[$i]}"; done
    echo "  0) none: sign ad-hoc"
  } >&2
  local pick
  read -r -p "Number [1]: " pick </dev/tty
  pick="${pick:-1}"
  if ! [[ "$pick" =~ ^[0-9]+$ ]] || [ "$pick" -eq 0 ] || [ "$pick" -gt ${#ids[@]} ]; then
    echo "-"
    return
  fi
  local chosen="${ids[$((pick - 1))]}" save
  read -r -p "Save it to .env for next time? [Y/n] " save </dev/tty
  if [[ ! "$save" =~ ^[Nn] ]]; then
    echo "CODESIGN_IDENTITY=\"$chosen\"" >> "$ENV_FILE"
    echo "    saved to .env" >&2
  fi
  echo "$chosen"
}

SIGN_ID="${CODESIGN_IDENTITY:-$(env_value CODESIGN_IDENTITY)}"
if [ -z "$SIGN_ID" ]; then
  if [ -t 0 ] && [ -t 1 ]; then SIGN_ID="$(choose_identity)"; else SIGN_ID="-"; fi
fi
if [ "$SIGN_ID" = "-" ]; then
  echo "==> Signing ad-hoc (macOS may ask for permissions again)"
else
  echo "==> Signing with: $SIGN_ID"
fi

echo "==> Building (release)"
swift build -c release
BIN_DIR="$(swift build -c release --show-bin-path)"

echo "==> Assembling $APP"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources" "$APP/Contents/Library/LaunchAgents"
cp "$BIN_DIR/$APP_BIN" "$APP/Contents/MacOS/$APP_BIN"
cp "$BIN_DIR/$AGENT_BIN" "$APP/Contents/MacOS/$AGENT_BIN"
cp "$ROOT/packaging/Info.plist" "$APP/Contents/Info.plist"
cp "$ROOT/packaging/agent.plist" "$APP/Contents/Library/LaunchAgents/$AGENT_LABEL.plist"
VERSION="$(sed -n 's/.*static let version = "\(.*\)".*/\1/p' "$ROOT/Sources/BridgeCore/Paths.swift")"
/usr/libexec/PlistBuddy -c "Set :CFBundleShortVersionString $VERSION" "$APP/Contents/Info.plist"
/usr/libexec/PlistBuddy -c "Set :CFBundleVersion $(date +%Y%m%d%H%M)" "$APP/Contents/Info.plist"

# Inner code first, then the bundle. The agent is signed as part of the app so
# macOS attributes its Calendars/Reminders access to "iCloud MCP Bridge".
codesign --force --sign "$SIGN_ID" --identifier "$AGENT_LABEL" "$APP/Contents/MacOS/$AGENT_BIN"
codesign --force --sign "$SIGN_ID" --identifier "$APP_ID" "$APP"
codesign --verify --strict "$APP"
echo "    version $VERSION"

if [ "${1:-}" = "--install" ]; then
  if launchctl print "$GUI/local.mastermcp.server" >/dev/null 2>&1 || [ -f "$HOME/Library/LaunchAgents/local.mastermcp.server.plist" ]; then
    echo "==> Removing the old master-mcp LaunchAgent (its token is reused)"
    launchctl bootout "$GUI/local.mastermcp.server" 2>/dev/null || true
    rm -f "$HOME/Library/LaunchAgents/local.mastermcp.server.plist"
    rm -rf "$HOME/Applications/MasterMCP.app"
  fi

  echo "==> Installing to $INSTALL_DIR"
  INSTALLED="$INSTALL_DIR/$NAME.app/Contents/MacOS/$APP_BIN"
  # Deleting the app makes macOS drop its SMAppService registration, so note
  # whether the service was installed and register it again afterwards.
  WAS_REGISTERED=0
  if [ -x "$INSTALLED" ] && [ "$("$INSTALLED" --service-status 2>/dev/null)" = "Installed" ]; then
    WAS_REGISTERED=1
    # Unregister explicitly and wait for launchd to unload the job. The
    # registration pins the old binary's signature (launch constraint), so
    # registering the new build on top of it fails with OS_REASON_CODESIGNING
    # whenever the signature changes (always, when signing ad-hoc).
    "$INSTALLED" --unregister >/dev/null 2>&1 || true
    for _ in $(seq 1 20); do
      launchctl print "$GUI/$AGENT_LABEL" >/dev/null 2>&1 || break
      sleep 0.5
    done
  fi
  pkill -x "$APP_BIN" 2>/dev/null || true
  sleep 0.5
  rm -rf "$INSTALL_DIR/$NAME.app"
  cp -R "$APP" "$INSTALL_DIR/"
  if [ "$WAS_REGISTERED" = 1 ]; then
    # Registering straight after the copy can still pick up the old launch
    # constraint ("needs LWCR update", spawn fails with OS_REASON_CODESIGNING).
    # Cycling the registration from the new app clears it.
    "$INSTALLED" --register >/dev/null 2>&1 || true
    sleep 1
    "$INSTALLED" --unregister >/dev/null 2>&1 || true
    for _ in $(seq 1 20); do
      launchctl print "$GUI/$AGENT_LABEL" >/dev/null 2>&1 || break
      sleep 0.5
    done
    "$INSTALLED" --register >/dev/null 2>&1 || true
    sleep 3
    launchctl kickstart "$GUI/$AGENT_LABEL" 2>/dev/null || true
    sleep 3
    if launchctl print "$GUI/$AGENT_LABEL" 2>/dev/null | grep -q "job state = running"; then
      echo "    service re-registered and running the new build"
    else
      echo "    warning: the service did not start; check: launchctl print $GUI/$AGENT_LABEL" >&2
    fi
  fi
  open "$INSTALL_DIR/$NAME.app"
  if [ "$WAS_REGISTERED" = 0 ]; then
    echo "    opened; use Install Service in the window (first time), then look for the cloud in the menu bar"
  fi
fi
