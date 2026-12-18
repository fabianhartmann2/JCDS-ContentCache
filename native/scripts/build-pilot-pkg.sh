#!/bin/bash
set -euo pipefail

if [[ $# != 5 || ! $1 =~ ^[0-9]+[.][0-9]+[.][0-9]+$ || ! $2 =~ ^[A-Z0-9]{10}$ ]]; then
    echo "Usage: build-pilot-pkg.sh version team-id app-signing-identity installer-signing-identity output-directory" >&2
    exit 2
fi
version=$1
team=$2
app_identity=$3
installer_identity=$4
/usr/bin/install -d "$5"
output="$(cd "$5" && pwd)/JCDS-Asset-Cache-Pilot-$version.pkg"
[[ ! -e $output ]] || { echo "Package already exists at $output" >&2; exit 1; }
here=$(cd "$(dirname "$0")" && pwd)
cd "$here/.."
work=$(/usr/bin/mktemp -d "${TMPDIR:-/tmp}/jcds-pkg.XXXXXXXX")
trap '/bin/rm -rf "$work"' EXIT
root="$work/root"
scripts="$work/scripts"
app="Applications/JCDS Asset Cache.app"
app_identifier=ch.appfruit.JCDSCacher
cli="$app/Contents/MacOS/JCDSAssetCache"
cli_identifier=ch.appfruit.JCDSAssetCache.CLI
package_identifier=ch.appfruit.JCDSAssetCache
prefix=ch.appfruit.jcds-cache.platform
support="$root/Library/Application Support/$prefix"

/usr/bin/install -d -m 0755 "$root/Applications" "$scripts"
/usr/bin/install -d -m 0700 "$support"
if [[ -n ${JCDS_NOTARIZED_APP:-} ]]; then
    info="$JCDS_NOTARIZED_APP/Contents/Info.plist"
    [[ "$(/usr/bin/plutil -extract CFBundleVersion raw "$info")" == "$version" ]]
    [[ "$(/usr/bin/plutil -extract CFBundleIdentifier raw "$info")" == "$app_identifier" ]]
    /usr/bin/xcrun stapler validate "$JCDS_NOTARIZED_APP"
    /usr/bin/ditto "$JCDS_NOTARIZED_APP" "$root/$app"
else
    swift build -c release
    binaries=$(swift build -c release --show-bin-path)
    xcodebuild -project JCDSCachePlatform.xcodeproj -scheme PlatformAdmin -configuration Release \
        -destination 'platform=macOS,arch=arm64' -derivedDataPath "$PWD/.build/pilot-app" \
        CODE_SIGNING_ALLOWED=NO DEVELOPMENT_TEAM="$team" MARKETING_VERSION="$version" CURRENT_PROJECT_VERSION="$version" build

    /usr/bin/ditto "$PWD/.build/pilot-app/Build/Products/Release/JCDS Cacher.app" "$root/$app"
    widgets="$root/$app/Contents/PlugIns/CacheWidgets.appex"
    /usr/bin/codesign --force --options runtime --timestamp --sign "$app_identity" \
        --entitlements Widgets/CacheWidgets.entitlements "$widgets"
    /usr/bin/codesign --verify --strict -R="anchor apple generic and identifier \"ch.appfruit.JCDSCacher.Widgets\" and certificate leaf[subject.OU] = \"$team\"" "$widgets"
    broker="$root/$app/Contents/XPCServices/ch.appfruit.jcds-cache.platform.settings-authorization.xpc"
    /usr/bin/install -d -m 0755 "$broker/Contents/MacOS"
    /usr/bin/install -m 0644 Admin/SettingsAuthorization-Info.plist "$broker/Contents/Info.plist"
    /usr/bin/plutil -insert JCDSDeveloperTeam -string "$team" "$broker/Contents/Info.plist"
    /usr/bin/install -m 0755 "$binaries/JCDSSettingsAuthorization" "$broker/Contents/MacOS/JCDSSettingsAuthorization"
    /usr/bin/codesign --force --options runtime --timestamp --sign "$app_identity" "$broker"
    services="$root/$app/Contents/Helpers/JCDS Asset Cache Services.app"
    /usr/bin/install -d -m 0755 "$services/Contents/MacOS" "$services/Contents/Library/LaunchDaemons"
    /usr/bin/install -m 0644 Admin/ServiceRegistration-Info.plist "$services/Contents/Info.plist"
    /usr/bin/plutil -replace CFBundleVersion -string "$version" "$services/Contents/Info.plist"
    revision=$(/usr/bin/git rev-parse --verify HEAD 2>/dev/null || echo unknown)
    /usr/bin/plutil -insert JCDSSourceRevision -string "$revision" "$services/Contents/Info.plist"
    /usr/bin/install -m 0755 "$binaries/JCDSServiceRegistration" "$services/Contents/MacOS/JCDSServiceRegistration"
    for service in gateway helper; do
        label="$prefix.$service"
        case $service in gateway) executable=JCDSCacheGateway ;; helper) executable=JCDSCacheHelper ;; esac
        destination="$services/Contents/MacOS/$executable"
        /usr/bin/install -m 0755 "$binaries/$executable" "$destination"
        /usr/bin/codesign --force --options runtime --timestamp --sign "$app_identity" --identifier "$label" "$destination"
        /usr/bin/codesign --verify --strict -R="anchor apple generic and identifier \"$label\" and certificate leaf[subject.OU] = \"$team\"" "$destination"
        definition="$services/Contents/Library/LaunchDaemons/$label.plist"
        /usr/bin/install -m 0644 "launchd/$label.plist" "$definition"
        /usr/libexec/PlistBuddy -c "Set :ProgramArguments:2 $team" "$definition"
        /usr/bin/plutil -lint "$definition"
    done
    /usr/bin/codesign --force --options runtime --timestamp --sign "$app_identity" "$services"
    /usr/bin/install -m 0755 "$binaries/JCDSAssetCache" "$root/$cli"
    /usr/bin/codesign --force --options runtime --timestamp --sign "$app_identity" \
        --identifier "$cli_identifier" "$root/$cli"
    /usr/bin/codesign --force --options runtime --timestamp --sign "$app_identity" \
        --entitlements Admin/PlatformAdmin.entitlements "$root/$app"
fi
/usr/bin/codesign --verify --strict --deep "$root/$app"
/usr/bin/codesign --verify --strict -R="anchor apple generic and certificate leaf[subject.OU] = \"$team\"" "$root/$app"
[[ -f "$root/$cli" && -x "$root/$cli" && ! -L "$root/$cli" ]] || {
    echo "The app bundle must contain the JCDSAssetCache executable." >&2
    exit 1
}
/usr/bin/codesign --verify --strict \
    -R="anchor apple generic and identifier \"$cli_identifier\" and certificate leaf[subject.OU] = \"$team\"" "$root/$cli"

if [[ -n ${JCDS_NOTARY_PROFILE:-} && -z ${JCDS_NOTARIZED_APP:-} ]]; then
    /usr/bin/ditto -c -k --keepParent "$root/$app" "$work/app.zip"
    /usr/bin/xcrun notarytool submit "$work/app.zip" --keychain-profile "$JCDS_NOTARY_PROFILE" --wait
    /usr/bin/xcrun stapler staple "$root/$app"
    /usr/bin/xcrun stapler validate "$root/$app"
fi

if [[ -n ${JCDS_SIGNED_APP_DIR:-} ]]; then
    /usr/bin/install -d "$JCDS_SIGNED_APP_DIR"
    /usr/bin/ditto "$root/$app" "$JCDS_SIGNED_APP_DIR/JCDS Cacher.app"
fi

# Keep the same package payload path so an upgrade replaces the old CLI file.
/usr/bin/install -d -m 0755 "$root/usr/local/bin"
/bin/ln -s "/$cli" "$root/usr/local/bin/JCDSAssetCache"

/usr/bin/install -m 0755 scripts/pilot-package/configure-pilot "$support/configure-pilot"
/usr/bin/install -m 0755 scripts/pilot-package/preinstall scripts/pilot-package/postinstall "$scripts/"
# The registrar's bundle signature depends on the Services app's Info.plist.
# Sign the installer copy separately so it can run outside the bundle.
installer_registrar="$scripts/JCDSServiceRegistration"
installer_registrar_id=ch.appfruit.JCDSAssetCache.InstallerRegistration
/usr/bin/install -m 0755 "$root/$app/Contents/Helpers/JCDS Asset Cache Services.app/Contents/MacOS/JCDSServiceRegistration" "$installer_registrar"
/usr/bin/codesign --force --options runtime --timestamp --sign "$app_identity" \
    --identifier "$installer_registrar_id" "$installer_registrar"
/usr/bin/codesign --verify --strict \
    -R="anchor apple generic and identifier \"$installer_registrar_id\" and certificate leaf[subject.OU] = \"$team\"" "$installer_registrar"
/usr/bin/sed "s/REPLACE_WITH_TEAM_ID/$team/g" scripts/pilot-package/launchd-functions > "$work/launchd-functions"
/usr/bin/install -m 0644 "$work/launchd-functions" "$support/launchd-functions"
/usr/bin/install -m 0644 "$work/launchd-functions" "$scripts/launchd-functions"
cat > "$work/components.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<array><dict>
    <key>RootRelativeBundlePath</key><string>Applications/JCDS Asset Cache.app</string>
    <!-- The pilot changed bundle identifier at this path. The preinstall
         script verifies the previous and current signed bundle identities. -->
    <key>BundleHasStrictIdentifier</key><false/>
    <key>BundleIsRelocatable</key><false/>
    <key>BundleIsVersionChecked</key><false/>
    <key>BundleOverwriteAction</key><string>upgrade</string>
</dict></array>
</plist>
PLIST
/usr/bin/pkgbuild --root "$root" --component-plist "$work/components.plist" --scripts "$scripts" \
    --identifier "$package_identifier" --version "$version" --install-location / "$work/pilot.pkg"
cat > "$work/requirements.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>os</key><array><string>26.0</string></array>
    <key>arch</key><array><string>arm64</string></array>
</dict>
</plist>
PLIST
/usr/bin/productbuild --synthesize --product "$work/requirements.plist" --package "$work/pilot.pkg" "$work/Distribution.synthesized"
/usr/bin/awk -v app_id="$app_identifier" -v version="$version" '
    { print }
    /^<installer-gui-script[[:space:]>]/ {
        print "    <title>JCDS Asset Cache</title>"
        printf "    <product id=\"%s\" version=\"%s\"/>\n", app_id, version
    }
' "$work/Distribution.synthesized" > "$work/Distribution"
/usr/bin/productbuild --distribution "$work/Distribution" --package-path "$work" \
    --sign "$installer_identity" "$work/signed.pkg"
if [[ -n ${JCDS_NOTARY_PROFILE:-} ]]; then
    /usr/bin/xcrun notarytool submit "$work/signed.pkg" --keychain-profile "$JCDS_NOTARY_PROFILE" --wait
    /usr/bin/xcrun stapler staple "$work/signed.pkg"
    /usr/bin/xcrun stapler validate "$work/signed.pkg"
    /usr/sbin/spctl --assess --type install --verbose "$work/signed.pkg"
fi
/usr/sbin/pkgutil --check-signature "$work/signed.pkg"
/bin/mv "$work/signed.pkg" "$output"
printf '%s\n' "$output"
