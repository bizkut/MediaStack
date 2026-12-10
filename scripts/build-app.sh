#!/bin/bash
# Build MediaStack.app into ./build and sign it.
# Usage: scripts/build-app.sh [debug|release] [--public]
#   --public  build for distribution: refuses to run when Defaults/ exists (it holds secrets copied from a
#             live stack); also implied by CI=true.
# Environment:
#   MEDIASTACK_SIGN_IDENTITY  codesigning identity (default: "MediaStack Local Code Signing" when it is in
#                             the keychain, else ad-hoc)
#   MEDIASTACK_VERSION        stamps CFBundleShortVersionString and CFBundleVersion (e.g. 1.2.0; a leading v is dropped)
set -euo pipefail
cd "$(dirname "$0")/.."

CONFIG=release
PUBLIC=false
[[ "${CI:-}" == true ]] && PUBLIC=true
for arg in "$@"; do
  case "$arg" in
    debug|release) CONFIG=$arg ;;
    --public) PUBLIC=true ;;
    *) echo "usage: scripts/build-app.sh [debug|release] [--public]" >&2; exit 64 ;;
  esac
done

# Fail before building: a public build must never carry private defaults.
if [[ $PUBLIC == true && -e Defaults ]]; then
  echo "error: Defaults/ exists; a public build must not bundle it (it holds API keys and logins)." >&2
  echo "       Build from a clean checkout, or drop --public for a private build." >&2
  exit 1
fi

LOCAL_IDENTITY="MediaStack Local Code Signing"
if [[ -n "${MEDIASTACK_SIGN_IDENTITY:-}" ]]; then
  IDENTITY=$MEDIASTACK_SIGN_IDENTITY
# Without -v: the self-signed local identity is not trusted for policy checks, but codesign can use it.
elif grep -qF "\"$LOCAL_IDENTITY\"" < <(security find-identity -p codesigning 2>/dev/null); then
  IDENTITY=$LOCAL_IDENTITY
else
  IDENTITY=-
  echo "note: no signing identity (MEDIASTACK_SIGN_IDENTITY or \"$LOCAL_IDENTITY\"; see scripts/make-cert.sh)," \
    "signing ad-hoc; macOS privacy permissions will not survive rebuilds" >&2
fi

swift build -c "$CONFIG" --product MediaStack
BIN="$(swift build -c "$CONFIG" --show-bin-path)/MediaStack"

APP=build/MediaStack.app
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN" "$APP/Contents/MacOS/MediaStack"
cp Resources/Info.plist "$APP/Contents/Info.plist"
if [[ -n "${MEDIASTACK_VERSION:-}" ]]; then
  VERSION=${MEDIASTACK_VERSION#v}
  plutil -replace CFBundleShortVersionString -string "$VERSION" "$APP/Contents/Info.plist"
  plutil -replace CFBundleVersion -string "$VERSION" "$APP/Contents/Info.plist"
fi
# App icon and menu bar template (built by: swift scripts/make-icon.swift LOGO.png MENUBAR_LOGO.png).
cp Resources/AppIcon.icns Resources/MenuBarIcon.png Resources/MenuBarIcon@2x.png "$APP/Contents/Resources/"
# Private builds only: settings-only defaults for seeding a new config folder (scripts/make-defaults.sh;
# they contain secrets). Without them the app creates fresh stacks.
if [[ $PUBLIC == false && -d Defaults ]]; then
  cp -R Defaults "$APP/Contents/Resources/Defaults"
  chmod -R go-rwx "$APP/Contents/Resources/Defaults"
  echo "note: bundled private Defaults/; never share this build" >&2
fi

codesign --force --options runtime --timestamp=none -s "$IDENTITY" "$APP"
codesign --verify --strict "$APP"
echo "$PWD/$APP"
