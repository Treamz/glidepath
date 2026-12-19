#!/bin/sh
# Builds a signed, notarized Glidepath and publishes it as a GitHub release.
#
#   scripts/release.sh 0.2.0
#
# Needs, once: an Apple Distribution certificate in the login keychain, and a
# notarytool profile named "glidepath" (xcrun notarytool store-credentials glidepath).
# The tag must not exist yet. Run from a clean main.
set -e
cd "$(dirname "$0")/.."

VERSION="$1"
[ -n "$VERSION" ] || { echo "Usage: scripts/release.sh <version>, e.g. 0.2.0"; exit 1; }
git diff --quiet || { echo "Commit or stash your changes first."; exit 1; }
git rev-parse "v$VERSION" >/dev/null 2>&1 && { echo "Tag v$VERSION already exists."; exit 1; }

echo "→ version $VERSION"
sed -i '' "s/MARKETING_VERSION: \".*\"/MARKETING_VERSION: \"$VERSION\"/" project.yml
xcodegen generate -q

echo "→ build (Release)"
xcodebuild -project Glidepath.xcodeproj -scheme Glidepath -configuration Release \
  -derivedDataPath build -allowProvisioningUpdates build | grep -E "error:|BUILD" | tail -3

APP="build/Build/Products/Release/Glidepath.app"
codesign --verify --strict --verbose=2 "$APP"
echo "→ zip"
rm -f "build/Glidepath-$VERSION.zip"
ditto -c -k --keepParent "$APP" "build/Glidepath-$VERSION.zip"

echo "→ notarize (this takes a few minutes)"
xcrun notarytool submit "build/Glidepath-$VERSION.zip" --keychain-profile glidepath --wait
xcrun stapler staple "$APP"
ditto -c -k --keepParent "$APP" "build/Glidepath-$VERSION.zip"
spctl --assess --type execute --verbose "$APP" || echo "(spctl warning above is fine if it says 'accepted')"

echo "→ release"
git add project.yml
git commit -qm "Release $VERSION" || true
git tag -a "v$VERSION" -m "Glidepath $VERSION"
git push origin main "v$VERSION"
gh release create "v$VERSION" "build/Glidepath-$VERSION.zip" \
  --title "Glidepath $VERSION" \
  --notes-file docs/release-notes.md
echo "Done: $(gh release view "v$VERSION" --json url --jq .url)"
