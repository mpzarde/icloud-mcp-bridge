# iCloud MCP Bridge. The project is generated from project.yml with XcodeGen.
#
#   make              build build/iCloud MCP Bridge.app (Release, signed)
#   make install      build, replace /Applications/iCloud MCP Bridge.app, restart the service
#   make dev          build the agent (Debug) and run it on ports 18765/18764
#   make smoke        MCP smoke test against the running agent (URL=... to pick another)
#   make open         generate and open the project in Xcode
#   make identities   list signing certificates for CODESIGN_IDENTITY
#   make uninstall    unregister the service and delete the installed app (keeps settings)
#   make clean
#
# Signing: CODESIGN_IDENTITY from the environment or .env (see .env.example), e.g.
# "Apple Development: Name (XXXXXXXXXX)". A real certificate keeps the macOS
# permissions across rebuilds; without one the app is signed ad-hoc.

-include .env

NAME        := iCloud MCP Bridge
APP_BIN     := iCloudBridge
AGENT_LABEL := local.icloudmcpbridge.agent
PROJECT     := iCloudBridge.xcodeproj
DERIVED     := .build/xcode
APP         := build/$(NAME).app
INSTALL_DIR ?= /Applications
INSTALLED   := $(INSTALL_DIR)/$(NAME).app
GUI         := gui/$(shell id -u)

VERSION     := $(shell sed -n 's/.*static let version = "\(.*\)".*/\1/p' Sources/BridgeCore/Paths.swift)
BUILD_NUM   := $(shell date +%Y%m%d%H%M)
SIGN_ID     := $(or $(subst ",,$(CODESIGN_IDENTITY)),-)
# Package resource bundles (SwiftNIO's privacy manifests) need a team when signing
# with a certificate; it's the certificate's OU. Override with DEVELOPMENT_TEAM.
TEAM_ID      = $(or $(subst ",,$(DEVELOPMENT_TEAM)),$(if $(filter -,$(SIGN_ID)),,$(shell security find-certificate -c '$(SIGN_ID)' -p 2>/dev/null | openssl x509 -noout -subject 2>/dev/null | sed -n 's/.*OU *= *\([A-Z0-9]*\).*/\1/p')))

XCODEBUILD   = xcodebuild -project $(PROJECT) -derivedDataPath $(DERIVED) -destination 'generic/platform=macOS' -quiet \
               CODE_SIGN_STYLE=Manual CODE_SIGN_IDENTITY='$(SIGN_ID)' DEVELOPMENT_TEAM='$(TEAM_ID)' MARKETING_VERSION=$(VERSION) CURRENT_PROJECT_VERSION=$(BUILD_NUM)

# Wait (up to 10 s) for launchd to unload the agent.
WAIT_UNLOADED := for i in $$(seq 1 20); do launchctl print $(GUI)/$(AGENT_LABEL) >/dev/null 2>&1 || break; sleep 0.5; done

.PHONY: all build generate install dev smoke open identities uninstall clean

all: build

$(PROJECT): project.yml
	xcodegen generate --quiet

generate:
	xcodegen generate --quiet

build: $(PROJECT)
	@if [ "$(SIGN_ID)" = "-" ]; then echo "==> Signing ad-hoc (macOS may ask for permissions again; see make identities)"; \
	 else echo "==> Signing with: $(SIGN_ID)"; fi
	@echo "==> Building $(VERSION) ($(BUILD_NUM))"
	$(XCODEBUILD) -scheme $(APP_BIN) -configuration Release build
	@rm -rf "$(APP)" && mkdir -p build
	@ditto "$(DERIVED)/Build/Products/Release/$(NAME).app" "$(APP)"
	@codesign --verify --strict "$(APP)"
	@echo "    $(APP)"

# The service registration pins the installed binary's signature, so: unregister
# and wait for launchd to unload it, swap the app, then register again from the
# new app, cycling once because registering straight after the copy can keep the
# old launch constraint (OS_REASON_CODESIGNING, "needs LWCR update").
# Deleting the app also drops the registration, so only re-register if it was installed.
install: build
	@if launchctl print $(GUI)/local.mastermcp.server >/dev/null 2>&1 || [ -f "$$HOME/Library/LaunchAgents/local.mastermcp.server.plist" ]; then \
	  echo "==> Removing the old master-mcp LaunchAgent (its token is reused)"; \
	  launchctl bootout $(GUI)/local.mastermcp.server 2>/dev/null || true; \
	  rm -f "$$HOME/Library/LaunchAgents/local.mastermcp.server.plist"; \
	  rm -rf "$$HOME/Applications/MasterMCP.app"; \
	fi
	@echo "==> Installing to $(INSTALL_DIR)"
	@bin="$(INSTALLED)/Contents/MacOS/$(APP_BIN)"; registered=0; \
	if [ -x "$$bin" ] && [ "$$("$$bin" --service-status 2>/dev/null)" = "Installed" ]; then \
	  registered=1; "$$bin" --unregister >/dev/null 2>&1 || true; $(WAIT_UNLOADED); \
	fi; \
	pkill -x $(APP_BIN) 2>/dev/null || true; sleep 0.5; \
	rm -rf "$(INSTALLED)"; ditto "$(APP)" "$(INSTALLED)"; \
	if [ $$registered = 1 ]; then \
	  "$$bin" --register >/dev/null 2>&1 || true; sleep 1; \
	  "$$bin" --unregister >/dev/null 2>&1 || true; $(WAIT_UNLOADED); \
	  "$$bin" --register >/dev/null 2>&1 || true; sleep 3; \
	  launchctl kickstart $(GUI)/$(AGENT_LABEL) 2>/dev/null || true; sleep 3; \
	  if launchctl print $(GUI)/$(AGENT_LABEL) 2>/dev/null | grep -q "job state = running"; then \
	    echo "    service re-registered and running the new build"; \
	  else echo "    warning: the service did not start; check: launchctl print $(GUI)/$(AGENT_LABEL)" >&2; fi; \
	fi; \
	open "$(INSTALLED)"; \
	if [ $$registered = 0 ]; then echo "    opened; use Install Service in the window (first time), then look for the cloud in the menu bar"; fi

# Run from Terminal, permissions are checked against Terminal anyway, so sign ad-hoc.
dev: SIGN_ID := -
dev: $(PROJECT)
	$(XCODEBUILD) -scheme bridge-agent -configuration Debug build
	$(DERIVED)/Build/Products/Debug/bridge-agent --port 18765 --control-port 18764 $(ARGS)

URL ?= http://127.0.0.1:18765
smoke:
	scripts/smoke-test.sh $(URL)

open: generate
	open $(PROJECT)

identities:
	@security find-identity -v -p codesigning

uninstall:
	@if [ -x "$(INSTALLED)/Contents/MacOS/$(APP_BIN)" ]; then "$(INSTALLED)/Contents/MacOS/$(APP_BIN)" --unregister || true; fi
	@launchctl bootout $(GUI)/$(AGENT_LABEL) 2>/dev/null || true
	@pkill -x $(APP_BIN) 2>/dev/null || true
	rm -rf "$(INSTALLED)"
	@echo "Removed. Settings and tokens stay in ~/Library/Application Support/icloud-mcp-bridge. To also revoke permissions:"
	@echo "  tccutil reset Calendar local.icloudmcpbridge.app; tccutil reset Reminders local.icloudmcpbridge.app; tccutil reset Photos local.icloudmcpbridge.app"

clean:
	rm -rf $(DERIVED) build $(PROJECT)
