APP_NAME := Imba-Context
ifeq ($(HALLE_STAGING),1)
APP_NAME := Imba-Context Staging
endif
DIST := dist/$(APP_NAME).app
INSTALL_DIR := /Applications/$(APP_NAME).app

# Single source of truth: the repository root VERSION file. An explicit
# VERSION=x.y.z on the command line or in the environment still wins, and the
# resolver validates X.Y.Z either way.
VERSION ?= $(shell ./scripts/version.sh)
export VERSION

# Opt in only for the legacy broken local CLT installation.
ifeq ($(TOOLCHAIN_WORKAROUND),1)
export SWIFTPM_CUSTOM_LIBS_DIR := $(CURDIR)/.toolchain-fix
TOOLCHAIN_DEP := toolchain-fix
endif

.PHONY: build test script-tests app release install run cert toolchain-fix clean version check-install-version

version:
	@./scripts/version.sh

toolchain-fix:
	./scripts/fix-toolchain.sh

build: $(TOOLCHAIN_DEP)
	swift build

# The shell-level guards, which need no Swift build. Cheap, so they run first.
script-tests:
	./scripts/tests/check-install-version-test.sh
	./scripts/tests/release-notes-test.sh
	./scripts/tests/entitlements-test.sh

test: $(TOOLCHAIN_DEP) script-tests
	swift test

app: $(TOOLCHAIN_DEP)
	./scripts/build.sh

release:
	./scripts/release.sh

# Compare the built bundle with the installed one without installing anything.
check-install-version:
	./scripts/check-install-version.sh "$(DIST)" "$(INSTALL_DIR)"

# Never replace an installed app with an older build or while Imba-Context is running; FORCE=1 overrides.
install: app
	./scripts/check-install-version.sh "$(DIST)" "$(INSTALL_DIR)"
	@if [ "$${FORCE:-0}" != "1" ] && pgrep -x "$(APP_NAME)" >/dev/null 2>&1; then \
		echo "Refusing to replace $(INSTALL_DIR) while $(APP_NAME) is running. Quit $(APP_NAME) first (or pass FORCE=1)." >&2; \
		exit 1; \
	fi
ifneq ($(HALLE_STAGING),1)
	python3 scripts/check-account-release.py mac
endif
	rm -rf "$(INSTALL_DIR)"
	ditto "$(DIST)" "$(INSTALL_DIR)"

# Always launch via LaunchServices (open) — notifications/TCC break when the
# executable is run directly.
run: install
	open "$(INSTALL_DIR)"

# One-time self-signed "Hall-e Dev" identity. Build with it via
# SIGNING_MODE=local-cert so macOS permission grants survive rebuilds.
cert:
	./scripts/make-cert.sh

clean:
	rm -rf .build dist
