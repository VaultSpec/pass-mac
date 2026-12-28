#!/bin/sh
# Xcode's "Add vsp" step: puts the Rust vsp in the app's Contents/MacOS and signs it as the Swift one was signed
# (identifier "vsp", hardened runtime), so the app's check of its own vsp and the release scripts are unchanged.
# vsp comes from pass-core's release: vsp-macos.zip for the version PassCore/Package.swift pins, checked against
# scripts/vsp.lock ("<version> <sha256>") and kept in DerivedData. PASS_CORE_VSP=<file> uses a vsp you built with
# pass-core's scripts/build-vsp-mac.sh instead, as PASS_CORE_PATH does for the library.
set -eu
dest="$TARGET_BUILD_DIR/$EXECUTABLE_FOLDER_PATH/vsp"
if [ -n "${PASS_CORE_VSP:-}" ]; then
  src=$PASS_CORE_VSP
  [ -f "$src" ] || { echo "error: PASS_CORE_VSP is $src, which isn't a file."; exit 1; }
else
  read -r version sum < "$SRCROOT/scripts/vsp.lock"
  pinned=$(sed -n 's/.*pass-core", exact: "\([^"]*\)".*/\1/p' "$SRCROOT/PassCore/Package.swift")
  [ "$version" = "$pinned" ] || { echo "error: scripts/vsp.lock is for pass-core $version, but PassCore pins $pinned."; exit 1; }
  cache="$PROJECT_TEMP_DIR/vsp-$version"
  src="$cache/vsp"
  if [ ! -f "$src" ]; then
    mkdir -p "$cache"
    zip="$cache/vsp-macos.zip"
    curl -fsSL --retry 3 -o "$zip" "https://github.com/VaultSpec/pass-core/releases/download/v$version/vsp-macos.zip" ||
      { echo "error: Couldn't download vsp $version from pass-core's releases."; exit 1; }
    got=$( (shasum -a 256 "$zip" 2>/dev/null || sha256sum "$zip") | cut -d' ' -f1)
    [ "$got" = "$sum" ] || { rm -f "$zip"; echo "error: vsp-macos.zip $version has checksum $got, not $sum (scripts/vsp.lock)."; exit 1; }
    (cd "$cache" && unzip -oq vsp-macos.zip vsp && rm vsp-macos.zip)
  fi
fi
mkdir -p "$(dirname "$dest")"
cp -f "$src" "$dest"
chmod 755 "$dest"
if [ "${CODE_SIGNING_ALLOWED:-NO}" = YES ] && [ -n "${EXPANDED_CODE_SIGN_IDENTITY:-}" ]; then
  codesign --force --sign "$EXPANDED_CODE_SIGN_IDENTITY" --identifier vsp --options runtime "$dest"
fi
