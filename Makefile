# Glidepath — `make bootstrap && make run`
APP      := build/Build/Products/Debug/Glidepath.app
INSTALL  := /Applications/Glidepath.app
XCB      := xcodebuild -project Glidepath.xcodeproj -scheme Glidepath -configuration Debug -derivedDataPath build -allowProvisioningUpdates

.PHONY: bootstrap build run demo test permissions clean

bootstrap:
	@command -v xcodebuild >/dev/null || { echo "Install Xcode 26 or later first."; exit 1; }
	@command -v xcodegen >/dev/null || { echo "Installing XcodeGen…"; brew install xcodegen; }
	@[ -f Config/Local.xcconfig ] || { cp Config/Local.example.xcconfig Config/Local.xcconfig; \
	  sed -i '' 's/^CODE_SIGN_STYLE.*//; s/^CODE_SIGN_IDENTITY.*//; s/^DEVELOPMENT_TEAM.*//' Config/Local.xcconfig; \
	  echo "Created Config/Local.xcconfig (ad-hoc signing). Put your team ID in it to keep permissions across rebuilds."; }
	xcodegen generate
	@echo "Ready. Now: make run"

build:
	@[ -d Glidepath.xcodeproj ] || xcodegen generate
	set -o pipefail; $(XCB) build | grep -E "error:|warning:|BUILD"

# Installed to /Applications so macOS keeps its permissions in one place.
run: build
	@pkill -x Glidepath 2>/dev/null; sleep 1; ditto "$(APP)" "$(INSTALL)"; open "$(INSTALL)"
	@echo "Glidepath is running: press ⌃⌥Space. Log: ~/Library/Logs/Glidepath/glidepath.log"

# Runs a built-in scenario on the demo planner (no keys, no network): make demo N=1|2|3
N ?= 1
demo: build
	@pkill -x Glidepath 2>/dev/null; sleep 1; ditto "$(APP)" "$(INSTALL)"; open -n "$(INSTALL)" --args --demo $(N)

test:
	@[ -d Glidepath.xcodeproj ] || xcodegen generate
	set -o pipefail; $(XCB) test | grep -E "error:|Executed|TEST (SUCCEEDED|FAILED)"

permissions:
	@scripts/permissions-check.sh

clean:
	rm -rf build Glidepath.xcodeproj
