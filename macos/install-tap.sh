#!/usr/bin/env bash
#
# Build Ghostty TAP and install it, replacing any previous install.
#
# Usage: macos/install-tap.sh [extra zig build args...]
#
# Set INSTALL_DIR to install somewhere other than /Applications.
#
# The app is signed with your developer certificate, if you have one. See
# sign-app.sh, including for CODESIGN_IDENTITY.

set -euo pipefail

cd "$(dirname "$0")/.."

app="Ghostty TAP.app"
built="macos/build/ReleaseLocal/$app"
install_dir="${INSTALL_DIR:-/Applications}"
dest="$install_dir/$app"

zig build -Doptimize=ReleaseFast -Dxcframework-target=native "$@"
codesign --verify --deep --strict "$built"

# Stage next to the destination so the final step is a rename. A failed copy
# then never leaves a broken install, and a running copy keeps its open files.
stage="$(mktemp -d "$install_dir/.ghostty-tap.XXXXXX")"
trap 'rm -rf "$stage"' EXIT
ditto "$built" "$stage/new.app"

macos/sign-app.sh "$stage/new.app"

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
