# iCloud MCP Bridge. The project is generated from project.yml with XcodeGen.
#
#   make              build build/iCloud MCP Bridge.app (Release, signed)
#   make install      build, replace /Applications/iCloud MCP Bridge.app, restart the service
#   make dev          build the agent (Debug) and run it on ports 18765/18764
#   make smoke        MCP smoke test against the running agent (URL=... to pick another)
#   make open         generate and open the project in Xcode
#   make identities   list signing certificates for CODESIGN_IDENTITY
#   make signing-keychain P12=cert.p12   one-time: a keychain that signs over SSH (see below)
#   make uninstall    unregister the service and delete the installed app (keeps settings)
#   make clean
#
# Signing: CODESIGN_IDENTITY from the environment or .env (see .env.example), e.g.
# "Apple Development: Name (XXXXXXXXXX)". A real certificate keeps the macOS
# permissions across rebuilds; without one the app is signed ad-hoc.
#
# Over SSH the login keychain is locked and can't prompt, so codesign fails with
# errSecInternalComponent. `make signing-keychain P12=...` imports the certificate
# and its key into a separate keychain whose password goes in .env
# (SIGNING_KEYCHAIN_PASSWORD); every build unlocks it and signs from it. Without
# it, a build in a terminal asks once for the login keychain's password.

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

# The separate signing keychain, used when it exists and .env has its password.
SIGNING_KEYCHAIN ?= $(HOME)/Library/Keychains/bridge-signing.keychain-db
KC_PASSWORD  := $(subst ",,$(SIGNING_KEYCHAIN_PASSWORD))
USE_KC       := $(if $(KC_PASSWORD),$(shell test -f '$(SIGNING_KEYCHAIN)' && echo yes))
KC_FLAGS      = $(if $(filter -,$(SIGN_ID)),,$(if $(USE_KC),OTHER_CODE_SIGN_FLAGS='--keychain "$(SIGNING_KEYCHAIN)"'))

XCODEBUILD   = xcodebuild -project $(PROJECT) -derivedDataPath $(DERIVED) -destination 'generic/platform=macOS' -quiet \
               CODE_SIGN_STYLE=Manual CODE_SIGN_IDENTITY='$(SIGN_ID)' DEVELOPMENT_TEAM='$(TEAM_ID)' $(KC_FLAGS) MARKETING_VERSION=$(VERSION) CURRENT_PROJECT_VERSION=$(BUILD_NUM)

# Wait (up to 10 s) for launchd to unload the agent.
WAIT_UNLOADED := for i in $$(seq 1 20); do launchctl print $(GUI)/$(AGENT_LABEL) >/dev/null 2>&1 || break; sleep 0.5; done

.PHONY: all build generate install dev smoke open identities signing-keychain unlock uninstall clean

all: build

$(PROJECT): project.yml
	xcodegen generate --quiet

generate:
	xcodegen generate --quiet

# Makes the signing key usable in this session: unlocks the signing keychain, or
# if there isn't one and the login keychain is locked (SSH), asks to unlock that.
unlock:
	@if [ "$(SIGN_ID)" = "-" ]; then exit 0; fi; \
	if [ -n "$(USE_KC)" ]; then \
	  security unlock-keychain -p '$(KC_PASSWORD)' '$(SIGNING_KEYCHAIN)'; \
	elif ! security show-keychain-info login.keychain-db >/dev/null 2>&1; then \
	  if [ -t 0 ]; then \
	    echo "==> The login keychain is locked in this session (SSH?). Unlock it to sign:"; \
	    security unlock-keychain login.keychain-db; \
	  else \
	    echo "error: the login keychain is locked and there's no terminal to unlock it." >&2; \
	    echo "       Set up a signing keychain once: make signing-keychain P12=cert.p12" >&2; exit 1; \
	  fi; \
	fi

build: $(PROJECT) unlock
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

# One-time setup for signing over SSH. P12 is the certificate with its private key,
# exported from Keychain Access (My Certificates > right-click > Export). Creates
# the keychain (password generated and saved to .env unless already set), imports
# the identity, lets codesign use the key without a prompt, and adds the keychain
# to the search list so Xcode sees the certificate.
P12 ?=
# zsh leaves ~ unexpanded in P12=~/..., so expand a leading ~ here.
P12_FILE = $(patsubst ~/%,$(HOME)/%,$(P12))
signing-keychain:
	@test -n "$(P12_FILE)" && test -f "$(P12_FILE)" || { echo "usage: make signing-keychain P12=path/to/cert.p12 (file not found: $(P12_FILE)) [P12_PASSWORD=...]" >&2; exit 2; }
	@kc='$(SIGNING_KEYCHAIN)'; pw='$(KC_PASSWORD)'; \
	if [ -f "$$kc" ] && [ -z "$$pw" ]; then echo "error: $$kc exists but .env has no SIGNING_KEYCHAIN_PASSWORD" >&2; exit 1; fi; \
	if [ -z "$$pw" ]; then pw=$$(openssl rand -hex 24); fi; \
	p12pw='$(P12_PASSWORD)'; \
	if [ -z "$$p12pw" ]; then printf "Password of $(P12_FILE): "; stty -echo </dev/tty; read -r p12pw </dev/tty; stty echo </dev/tty; echo; fi; \
	if [ ! -f "$$kc" ]; then security create-keychain -p "$$pw" "$$kc" || exit 1; fi; \
	security set-keychain-settings "$$kc" && \
	security unlock-keychain -p "$$pw" "$$kc" && \
	security import "$(P12_FILE)" -k "$$kc" -P "$$p12pw" -T /usr/bin/codesign -T /usr/bin/security && \
	security set-key-partition-list -S apple-tool:,apple:,codesign: -s -k "$$pw" "$$kc" >/dev/null || exit 1; \
	list=$$(security list-keychains -d user | sed -e 's/^ *"//' -e 's/"$$//'); \
	if ! printf '%s\n' "$$list" | grep -qxF "$$kc"; then \
	  nl=$$(printf '\n_'); IFS=$${nl%_}; security list-keychains -d user -s $$list "$$kc"; unset IFS; \
	fi; \
	if [ -z '$(KC_PASSWORD)' ]; then printf 'SIGNING_KEYCHAIN_PASSWORD="%s"\n' "$$pw" >> .env; echo "    keychain password saved to .env"; fi; \
	echo "==> Signing keychain ready: $$kc"; \
	security find-identity -v -p codesigning "$$kc"

uninstall:
	@if [ -x "$(INSTALLED)/Contents/MacOS/$(APP_BIN)" ]; then "$(INSTALLED)/Contents/MacOS/$(APP_BIN)" --unregister || true; fi
	@launchctl bootout $(GUI)/$(AGENT_LABEL) 2>/dev/null || true
	@pkill -x $(APP_BIN) 2>/dev/null || true
	rm -rf "$(INSTALLED)"
	@echo "Removed. Settings and tokens stay in ~/Library/Application Support/icloud-mcp-bridge. To also revoke permissions:"
	@echo "  tccutil reset Calendar local.icloudmcpbridge.app; tccutil reset Reminders local.icloudmcpbridge.app; tccutil reset Photos local.icloudmcpbridge.app"

clean:
	rm -rf $(DERIVED) build $(PROJECT)
