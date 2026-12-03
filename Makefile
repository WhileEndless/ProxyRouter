APP_NAME      := ProxyRouter
APP_BUNDLE    := build/$(APP_NAME).app
INSTALL_APP   := /Applications/$(APP_NAME).app

HELPER_LABEL  := io.github.whileendless.proxyrouter.helper
HELPER_SRC    := $(APP_BUNDLE)/Contents/Helpers/ProxyRouterHelper
HELPER_DST    := /Library/PrivilegedHelperTools/$(HELPER_LABEL)
PLIST_SRC     := Resources/$(HELPER_LABEL).plist
PLIST_DST     := /Library/LaunchDaemons/$(HELPER_LABEL).plist
SOCKET_PATH   := /var/run/$(HELPER_LABEL).sock

.PHONY: all build test install uninstall clean help

all: build

help:
	@echo "ProxyRouter targets:"
	@echo "  make build      Build release app bundle (build/ProxyRouter.app)"
	@echo "  make test       Run unit tests"
	@echo "  make install    Build, install to /Applications + Touch ID helper, and launch"
	@echo "  make uninstall  Stop app, remove /Applications/ProxyRouter.app and helper daemon"
	@echo "  make clean      Remove build artifacts"

build:
	@./build.sh

test:
	@swift test

install: build
	@echo "Stopping any running $(APP_NAME)..."
	@-osascript -e 'tell application "$(APP_NAME)" to quit' >/dev/null 2>&1 || true
	@sleep 1
	@-pkill -x $(APP_NAME) >/dev/null 2>&1 || true
	@echo "Installing $(INSTALL_APP) and Touch ID helper (requires sudo once)..."
	@sudo rm -rf "$(INSTALL_APP)"
	@sudo cp -R "$(APP_BUNDLE)" "$(INSTALL_APP)"
	@sudo xattr -dr com.apple.quarantine "$(INSTALL_APP)" >/dev/null 2>&1 || true
	@sudo mkdir -p /Library/PrivilegedHelperTools /Library/LaunchDaemons
	@sudo launchctl bootout "system/$(HELPER_LABEL)" >/dev/null 2>&1 || true
	@sudo rm -f "$(SOCKET_PATH)"
	@sudo install -m 755 -o root -g wheel "$(HELPER_SRC)" "$(HELPER_DST)"
	@sudo install -m 644 -o root -g wheel "$(PLIST_SRC)" "$(PLIST_DST)"
	@sudo launchctl bootstrap system "$(PLIST_DST)"
	@echo "Launching $(INSTALL_APP)..."
	@open "$(INSTALL_APP)"
	@echo "Done! ProxyRouter is running in the menu bar with Touch ID helper enabled."

uninstall:
	@echo "Stopping $(APP_NAME)..."
	@-osascript -e 'tell application "$(APP_NAME)" to quit' >/dev/null 2>&1 || true
	@sleep 1
	@-pkill -x $(APP_NAME) >/dev/null 2>&1 || true
	@echo "Removing $(INSTALL_APP) and privileged helper..."
	@sudo launchctl bootout "system/$(HELPER_LABEL)" >/dev/null 2>&1 || true
	@sudo rm -f "$(PLIST_DST)" "$(HELPER_DST)" "$(SOCKET_PATH)"
	@sudo rm -rf "$(INSTALL_APP)"
	@echo "Uninstalled. User config (if any) remains at ~/Library/Application Support/ProxyRouter/"

clean:
	@rm -rf build .build
