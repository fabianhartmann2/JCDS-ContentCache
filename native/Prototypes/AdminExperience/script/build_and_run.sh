#!/bin/bash
set -euo pipefail

root_dir="$(cd "$(dirname "$0")/.." && pwd)"
cd "$root_dir"

export DEVELOPER_DIR="${DEVELOPER_DIR:-/Applications/Xcode.app/Contents/Developer}"
swift build
bin_dir="$(swift build --show-bin-path)"
app_dir="$root_dir/dist/JCDS Admin Preview.app"
mkdir -p "$app_dir/Contents/MacOS"
install -m 755 "$bin_dir/JCDSAdminPreview" "$app_dir/Contents/MacOS/JCDSAdminPreview"
cat > "$app_dir/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleIdentifier</key>
    <string>ch.appfruit.JCDSAdminPreview</string>
    <key>CFBundleExecutable</key>
    <string>JCDSAdminPreview</string>
    <key>CFBundleName</key>
    <string>JCDS Admin Preview</string>
    <key>CFBundlePackageType</key>
    <string>APPL</string>
    <key>CFBundleShortVersionString</key>
    <string>1.0</string>
    <key>CFBundleVersion</key>
    <string>1</string>
    <key>LSMinimumSystemVersion</key>
    <string>26.0</string>
    <key>NSPrincipalClass</key>
    <string>NSApplication</string>
    <key>NSHighResolutionCapable</key>
    <true/>
</dict>
</plist>
PLIST
codesign --force --sign - "$app_dir"
plutil -lint "$app_dir/Contents/Info.plist"

mode="${1:-run}"
case "$mode" in
    --build-only) ;;
    --debug) exec lldb "$app_dir/Contents/MacOS/JCDSAdminPreview" ;;
    --logs)
        open "$app_dir"
        exec log stream --style compact --predicate 'process == "JCDSAdminPreview"'
        ;;
    --telemetry)
        open "$app_dir"
        exec log stream --style compact --predicate 'subsystem == "ch.appfruit.JCDSAdminPreview"'
        ;;
    --verify)
        shift
        open -n "$app_dir" --args "$@"
        for attempt in {1..20}; do
            if pgrep -q -x JCDSAdminPreview; then exit 0; fi
            sleep 0.25
        done
        exit 1
        ;;
    run) open "$app_dir" ;;
    *) open -n "$app_dir" --args "$@" ;;
esac
