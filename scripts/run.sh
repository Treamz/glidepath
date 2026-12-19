#!/bin/sh
# Builds, installs to /Applications and starts Glidepath.
#   scripts/run.sh          start normally
#   scripts/run.sh --demo   run the three demo scenarios one after another (no keys needed)
set -e
cd "$(dirname "$0")/.."
make build
pkill -x Glidepath 2>/dev/null || true; sleep 1
ditto build/Build/Products/Debug/Glidepath.app /Applications/Glidepath.app
if [ "$1" = "--demo" ]; then
  for n in 1 2 3; do
    echo "Demo scenario $n…"
    open -n /Applications/Glidepath.app --args --demo $n
    sleep 25
    pkill -x Glidepath 2>/dev/null || true; sleep 1
  done
  echo "Done. What happened is in ~/Library/Logs/Glidepath/glidepath.log"
else
  open /Applications/Glidepath.app
fi
