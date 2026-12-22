#!/usr/bin/env bash
#
# Sign a built Ghostty TAP app with a developer certificate.
#
# Usage: macos/sign-app.sh <path to app>
#
# macOS ties privacy permissions (Full Disk Access, Accessibility, ...) to the
# app's signature. An ad hoc signature changes with every build, so the app is
# signed with the first Apple Development certificate in the keychain, if any,
# for permissions to survive updates. Set CODESIGN_IDENTITY to a certificate
# name or hash to use another one, or to "-" to keep the ad hoc signature.

set -euo pipefail

app="$1"

identity="${CODESIGN_IDENTITY:-}"
if [ -z "$identity" ]; then
  identity="$(security find-identity -v -p codesigning |
    awk '/"Apple Development: / && !found { print $2; found = 1 }')"
fi

if [ -z "$identity" ] || [ "$identity" = "-" ]; then
  echo "warning: the app has an ad hoc signature, so macOS will forget its" >&2
  echo "privacy permissions (such as Full Disk Access) on every update." >&2
  exit 0
fi

# Inside out, because each signature seals the code nested in it. Only debug
# builds have the dylibs.
sparkle="Contents/Frameworks/Sparkle.framework"
for path in \
  "$sparkle/Versions/B/XPCServices/Downloader.xpc" \
  "$sparkle/Versions/B/XPCServices/Installer.xpc" \
  "$sparkle/Versions/B/Updater.app" \
  "$sparkle/Versions/B/Autoupdate" \
  "$sparkle" \
  "Contents/PlugIns/DockTilePlugin.plugin" \
  "Contents/MacOS/ghostty.debug.dylib" \
  "Contents/MacOS/__preview.dylib" \
  ""; do
  case "$path" in
    *.dylib) [ -e "$app/$path" ] || continue ;;
  esac
  codesign --force --sign "$identity" --timestamp=none \
    --preserve-metadata=identifier,entitlements,flags "$app/$path"
done
codesign --verify --deep --strict "$app"
