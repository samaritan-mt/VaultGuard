#!/bin/bash
# Builds VaultGuard.pkg for free download: universal, ad-hoc signed with hardened runtime, not notarized.
set -euo pipefail
cd "$(dirname "$0")"
export DEVELOPER_DIR="${DEVELOPER_DIR:-/Applications/Xcode.app/Contents/Developer}"

die() { echo "ERROR: $*" >&2; exit 1; }

WORK="$(mktemp -d)"
trap 'rm -rf "${WORK:?}"' EXIT

echo "Building VaultGuard (Release)..."
xcodebuild -project VaultGuard.xcodeproj -scheme VaultGuard -configuration Release \
    -destination 'generic/platform=macOS' -derivedDataPath "$WORK/dd" \
    ARCHS="x86_64 arm64" ONLY_ACTIVE_ARCH=NO CODE_SIGNING_ALLOWED=NO -quiet build

APP="$WORK/dd/Build/Products/Release/VaultGuard.app"
APPEX="$APP/Contents/PlugIns/VaultGuardFinder.appex"
[ -d "$APP" ] && [ -d "$APPEX" ] || die "build product not found"
VERSION="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$APP/Contents/Info.plist")"

echo "Ad-hoc signing..."
rm -f "$APP/Contents/embedded.provisionprofile" "$APPEX/Contents/embedded.provisionprofile"
xattr -cr "$APP"
# Inside out. The app gets no entitlements: restricted ones need an Apple-issued profile.
codesign --force --sign - --options runtime --entitlements VaultGuardFinder/VaultGuardFinder.entitlements "$APPEX"
codesign --force --sign - --options runtime "$APP"

echo "Verifying..."
codesign --verify --deep --strict "$APP" || die "codesign --verify failed"
for bundle in "$APP" "$APPEX"; do
    info="$(codesign -dv "$bundle" 2>&1)"
    grep -qE 'flags=0x[0-9a-f]+\([^)]*runtime' <<<"$info" || die "hardened runtime missing: $bundle"
    codesign -d --entitlements - --xml "$bundle" >"$WORK/entitlements.plist" 2>/dev/null \
        || die "cannot read entitlements: $bundle"
    for key in get-task-allow keychain-access-groups application-groups application-identifier com.apple.developer.; do
        ! grep -qF "$key" "$WORK/entitlements.plist" || die "forbidden entitlement $key: $bundle"
    done
    binary="$bundle/Contents/MacOS/$(/usr/libexec/PlistBuddy -c 'Print :CFBundleExecutable' "$bundle/Contents/Info.plist")"
    # one arch per call: newer lipo rejects a list
    lipo "$binary" -verify_arch x86_64 && lipo "$binary" -verify_arch arm64 || die "not universal: $binary"
done
# the extension was checked last, so entitlements.plist is still its own
[ "$(/usr/libexec/PlistBuddy -c 'Print :com.apple.security.app-sandbox' "$WORK/entitlements.plist" 2>/dev/null)" = true ] \
    || die "extension is not sandboxed"

echo "Building PKG $VERSION..."
mkdir "$WORK/root" "$WORK/scripts"
ditto "$APP" "$WORK/root/VaultGuard.app"

cat >"$WORK/scripts/postinstall" <<'EOF'
#!/bin/bash
APP_PATH="/Applications/VaultGuard.app"
APPEX_PATH="$APP_PATH/Contents/PlugIns/VaultGuardFinder.appex"

# Determine the console user (not root)
CONSOLE_USER=$(stat -f "%Su" /dev/console)

if [ "$CONSOLE_USER" = "root" ] || [ -z "$CONSOLE_USER" ]; then
    echo "Could not identify console user."
    exit 0
fi

# Register and enable the Finder extension
sudo -u "$CONSOLE_USER" pluginkit -a "$APPEX_PATH"
sudo -u "$CONSOLE_USER" pluginkit -e use -i com.vaultguard.finder

# Restart Finder to load it
sudo -u "$CONSOLE_USER" killall Finder || true
sleep 1

sudo -u "$CONSOLE_USER" open "$APP_PATH"

exit 0
EOF
chmod +x "$WORK/scripts/postinstall"

# Not relocatable: Installer must not "update" a stray copy elsewhere, postinstall expects /Applications
pkgbuild --analyze --root "$WORK/root" "$WORK/component.plist"
plutil -replace 0.BundleIsRelocatable -bool NO "$WORK/component.plist"
pkgbuild --root "$WORK/root" \
         --component-plist "$WORK/component.plist" \
         --scripts "$WORK/scripts" \
         --identifier "com.vaultguard.installer" \
         --version "$VERSION" \
         --install-location "/Applications" \
         "$WORK/component.pkg"
productbuild --synthesize --package "$WORK/component.pkg" "$WORK/distribution.xml"
productbuild --distribution "$WORK/distribution.xml" --package-path "$WORK" VaultGuard.pkg
shasum -a 256 VaultGuard.pkg >VaultGuard.pkg.sha256

echo "Created VaultGuard.pkg $VERSION and VaultGuard.pkg.sha256 (ad-hoc signed, not notarized)"
