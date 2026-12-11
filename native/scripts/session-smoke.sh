#!/bin/bash
set -euo pipefail

cd -- "$(dirname -- "$0")/.."
project_dir="$PWD"
app_bundle="$project_dir/DerivedData/Build/Products/Debug/JCDS Cacher.app"
daemon_products="$(swift build --show-bin-path)"
gateway="$daemon_products/JCDSCacheGateway"
helper="$daemon_products/JCDSCacheHelper"
gateway_label=ch.appfruit.jcds-cache.platform.gateway.session
helper_label=ch.appfruit.jcds-cache.platform.helper.session
domain="gui/$(id -u)"

test "$(id -u)" != 0
test -x "$app_bundle/Contents/MacOS/JCDS Cacher"
test -x "$gateway"
test -x "$helper"
launchctl print "$domain" >/dev/null
for label in "$gateway_label" "$helper_label"; do
    if launchctl print "$domain/$label" >/dev/null 2>&1; then
        printf 'Test service already registered: %s\n' "$label" >&2
        exit 1
    fi
done

proof_dir="$(mktemp -d /private/tmp/jcds-platform.XXXXXX)"
gateway_plist="$proof_dir/gateway.plist"
helper_plist="$proof_dir/helper.plist"
gateway_registered=false
helper_registered=false

cleanup() {
    result=$?
    if [[ "$result" != 0 ]]; then
        for log_file in "$proof_dir/gateway.log" "$proof_dir/helper.log"; do
            if [[ -s "$log_file" ]]; then sed -n '1,20p' "$log_file" >&2; fi
        done
    fi
    if $gateway_registered; then launchctl bootout "$domain/$gateway_label" || result=1; fi
    if $helper_registered; then launchctl bootout "$domain/$helper_label" || result=1; fi
    # Only the unique temporary directory created by mktemp above is removed.
    /bin/rm -r -- "$proof_dir"
    exit "$result"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

cdhash() {
    codesign -d --verbose=4 "$1" 2>&1 | sed -n 's/^CDHash=//p'
}

write_agent() {
    local plist="$1" label="$2" executable="$3" logfile="$4"
    plutil -create xml1 "$plist"
    plutil -insert Label -string "$label" "$plist"
    plutil -insert MachServices -json '{}' "$plist"
    # plutil key paths use dots as separators, so add the literal label in JSON.
    plutil -replace MachServices -json "{\"$label\":true}" "$plist"
    plutil -insert ProgramArguments -json '[]' "$plist"
    plutil -insert ProgramArguments.0 -string "$executable" "$plist"
    plutil -insert ProgramArguments.1 -string --session-proof "$plist"
    plutil -insert ProgramArguments.2 -string "$app_hash" "$plist"
    plutil -insert ProgramArguments.3 -string "$proof_dir" "$plist"
    plutil -insert StandardErrorPath -string "$logfile" "$plist"
    plutil -lint -s "$plist"
}

app_hash="$(cdhash "$app_bundle")"
gateway_hash="$(cdhash "$gateway")"
helper_hash="$(cdhash "$helper")"
[[ "$app_hash" =~ ^[0-9a-fA-F]{40}$ && "$gateway_hash" =~ ^[0-9a-fA-F]{40}$ && "$helper_hash" =~ ^[0-9a-fA-F]{40}$ ]]
codesign --verify --strict "$app_bundle"
codesign -d --xml --entitlements - "$app_bundle" > "$proof_dir/entitlements.plist" 2>/dev/null
test "$(plutil -extract 'com\.apple\.security\.app-sandbox' raw -o - "$proof_dir/entitlements.plist")" = true

write_agent "$helper_plist" "$helper_label" "$helper" "$proof_dir/helper.log"
write_agent "$gateway_plist" "$gateway_label" "$gateway" "$proof_dir/gateway.log"
launchctl bootstrap "$domain" "$helper_plist"
helper_registered=true
launchctl bootstrap "$domain" "$gateway_plist"
gateway_registered=true

probe() {
    "$app_bundle/Contents/MacOS/JCDS Cacher" --session-proof "$1" "$2"
}

probe helper "$helper_hash" > "$proof_dir/helper.json"
test "$(plutil -extract service raw -o - "$proof_dir/helper.json")" = helper
probe gateway "$gateway_hash" > "$proof_dir/gateway.json"
test "$(plutil -extract helperReachable raw -o - "$proof_dir/gateway.json")" = true

alternate="$proof_dir/OtherAdmin.app"
ditto "$app_bundle" "$alternate"
codesign --force --sign - --identifier ch.appfruit.jcds-cache.platform.other \
    --entitlements "$proof_dir/entitlements.plist" "$alternate"
test "$(cdhash "$alternate")" != "$app_hash"
if "$alternate/Contents/MacOS/JCDS Cacher" --session-proof gateway "$gateway_hash" \
    > "$proof_dir/unexpected.json" 2> "$proof_dir/rejection.log"; then
    printf 'A client with a different signature unexpectedly received a reply.\n' >&2
    exit 1
fi
printf 'Different client signature rejected (%s).\n' "$(sed -n '1p' "$proof_dir/rejection.log")"

if probe gateway "$helper_hash" > "$proof_dir/unexpected.json" 2> "$proof_dir/rejection.log"; then
    printf 'The client unexpectedly accepted the wrong server identity.\n' >&2
    exit 1
fi
printf 'Different server signature rejected (%s).\n' "$(sed -n '1p' "$proof_dir/rejection.log")"

launchctl bootout "$domain/$helper_label"
helper_registered=false
probe gateway "$gateway_hash" > "$proof_dir/gateway.json"
test "$(plutil -extract helperReachable raw -o - "$proof_dir/gateway.json")" = false
launchctl bootstrap "$domain" "$helper_plist"
helper_registered=true
probe helper "$helper_hash" > "$proof_dir/helper.json"
probe gateway "$gateway_hash" > "$proof_dir/gateway.json"
test "$(plutil -extract helperReachable raw -o - "$proof_dir/gateway.json")" = true
printf 'Sandboxed XPC, helper Unix socket, and helper restart verified for UID %s.\n' "$(id -u)"
