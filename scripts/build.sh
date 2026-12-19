#!/bin/sh
# Builds Glidepath (Debug). Same as `make build`.
set -e
cd "$(dirname "$0")/.."
[ -d Glidepath.xcodeproj ] || xcodegen generate
xcodebuild -project Glidepath.xcodeproj -scheme Glidepath -configuration Debug -derivedDataPath build -allowProvisioningUpdates build | grep -E "error:|warning:|BUILD"
