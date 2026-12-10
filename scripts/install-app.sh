#!/bin/bash
# Build MediaStack.app and install it to /Applications (the copy the login item points at), then launch it.
# Usage: scripts/install-app.sh [--no-build]
set -euo pipefail
cd "$(dirname "$0")/.."
DEST=/Applications/MediaStack.app

[[ "${1:-}" == "--no-build" ]] || scripts/build-app.sh release >/dev/null
[[ -d build/MediaStack.app ]] || { echo "build/MediaStack.app missing" >&2; exit 1; }

# Quit any running copy (build/ or /Applications) gracefully; never force-kill (it could drop unsaved settings).
osascript -e 'tell application id "local.media.MediaStack" to quit' >/dev/null 2>&1 || true
for _ in $(seq 1 50); do pgrep -f 'MediaStack.app/Contents/MacOS/MediaStack$' >/dev/null || break; sleep 0.2; done
if pgrep -f 'MediaStack.app/Contents/MacOS/MediaStack$' >/dev/null; then
    echo "MediaStack is still running (unsaved changes or a dialog?); quit it, then rerun with --no-build" >&2
    exit 1
fi

rm -rf "$DEST.new"
ditto build/MediaStack.app "$DEST.new"
codesign --verify --strict "$DEST.new"
rm -rf "$DEST"
mv "$DEST.new" "$DEST"
# Register the new bundle with LaunchServices so Spotlight, the Dock and login items find it.
/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister -f "$DEST"

open "$DEST"
echo "$DEST"
