#!/usr/bin/env bash
#
# Build Ghostty TAP and install it, replacing any previous install.
#
# Usage: macos/install-tap.sh [extra zig build args...]
#
# Set INSTALL_DIR to install somewhere other than /Applications.
#
# macOS ties privacy permissions (Full Disk Access, Accessibility, ...) to the
# app's signature. An ad hoc signature changes with every build, so the app is
# signed with the first Apple Development certificate in the keychain, if any,
# for permissions to survive updates. Set CODESIGN_IDENTITY to a certificate
# name or hash to use another one, or to "-" to keep the ad hoc signature.

set -euo pipefail

cd "$(dirname "$0")/.."

app="Ghostty TAP.app"
built="macos/build/ReleaseLocal/$app"
install_dir="${INSTALL_DIR:-/Applications}"
dest="$install_dir/$app"

identity="${CODESIGN_IDENTITY:-}"
if [ -z "$identity" ]; then
  identity="$(security find-identity -v -p codesigning |
    awk '/"Apple Development: / && !found { print $2; found = 1 }')"
fi

zig build -Doptimize=ReleaseFast -Dxcframework-target=native "$@"
codesign --verify --deep --strict "$built"

# Stage next to the destination so the final step is a rename. A failed copy
# then never leaves a broken install, and a running copy keeps its open files.
stage="$(mktemp -d "$install_dir/.ghostty-tap.XXXXXX")"
trap 'rm -rf "$stage"' EXIT
ditto "$built" "$stage/new.app"

if [ -n "$identity" ] && [ "$identity" != "-" ]; then
  # Inside out, because each signature seals the code nested in it.
  sparkle="Contents/Frameworks/Sparkle.framework"
  for path in \
    "$sparkle/Versions/B/XPCServices/Downloader.xpc" \
    "$sparkle/Versions/B/XPCServices/Installer.xpc" \
    "$sparkle/Versions/B/Updater.app" \
    "$sparkle/Versions/B/Autoupdate" \
    "$sparkle" \
    "Contents/PlugIns/DockTilePlugin.plugin" \
    ""; do
    codesign --force --sign "$identity" --timestamp=none \
      --preserve-metadata=identifier,entitlements,flags "$stage/new.app/$path"
  done
  codesign --verify --deep --strict "$stage/new.app"
else
  echo "warning: the app has an ad hoc signature, so macOS will forget its" >&2
  echo "privacy permissions (such as Full Disk Access) on every update." >&2
fi

if [ -e "$dest" ]; then mv "$dest" "$stage/old.app"; fi
if ! mv "$stage/new.app" "$dest"; then
  if [ -e "$stage/old.app" ]; then mv "$stage/old.app" "$dest"; fi
  exit 1
fi

# Xcode registers its build products with Launch Services. Drop those so that
# macOS resolves our bundle ID to the installed copy.
lsregister=/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister
"$lsregister" -u "$PWD/$built" >/dev/null 2>&1 || true
"$lsregister" -u "$PWD/zig-out/$app" >/dev/null 2>&1 || true
"$lsregister" -f "$dest"

echo "Installed $dest ($(git describe --always --dirty))"
if pgrep -qf "$dest/Contents/MacOS/ghostty"; then
  echo "Ghostty TAP is running; quit and reopen it to use the new build."
fi
