#!/bin/bash
set -euo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
secrets_file="$repo_root/Config/Secrets.xcconfig"
setup_guide="docs/google-oauth-setup.md"
derived_data="$repo_root/build/install"
built_app="$derived_data/Build/Products/Release/Broadcast.app"
install_dir="${BROADCAST_INSTALL_DIR:-/Applications}"
installed_app="$install_dir/Broadcast.app"
staged_app="$install_dir/.Broadcast.app.installing"
required_entitlements=(app-sandbox network.client network.server)

say() { printf '==> %s\n' "$1"; }
warn() { printf 'install.sh: warning: %s\n' "$1" >&2; }
fail() { printf 'install.sh: %s\n' "$1" >&2; exit 1; }

xcconfig_value() {
    sed -nE "s/^[[:space:]]*$1[[:space:]]*=[[:space:]]*//p" "$secrets_file" | tail -n 1 | sed -E 's#[[:space:]]*(//.*)?$##'
}

require_secrets() {
    [[ -f "$secrets_file" ]] || fail "Config/Secrets.xcconfig is missing. Copy Config/Secrets.example.xcconfig to Config/Secrets.xcconfig and set GOOGLE_CLIENT_ID and GOOGLE_CLIENT_SECRET as described in $setup_guide."
    [[ -n "$(xcconfig_value GOOGLE_CLIENT_ID)" ]] || fail "GOOGLE_CLIENT_ID in Config/Secrets.xcconfig is empty. Set it to your Desktop OAuth client ID as described in $setup_guide."
    [[ -n "$(xcconfig_value GOOGLE_CLIENT_SECRET)" ]] || warn "GOOGLE_CLIENT_SECRET in Config/Secrets.xcconfig is empty; Google will reject sign-in with invalid_client."
}

plist_value() {
    plutil -extract "$1" raw -o - "$built_app/Contents/Info.plist" 2>/dev/null
}

build_app() {
    say "Building Broadcast (Release)"
    xcodebuild -quiet \
        -project "$repo_root/Broadcast.xcodeproj" \
        -scheme Broadcast \
        -configuration Release \
        -destination 'platform=macOS' \
        -derivedDataPath "$derived_data" \
        build || fail "xcodebuild failed; see its errors above."
    [[ -d "$built_app" ]] || fail "xcodebuild finished but $built_app is missing."
    [[ -n "$(plist_value GoogleClientID)" ]] || fail "The built app has no Google client ID. Check Config/Secrets.xcconfig against $setup_guide."
}

sign_with_stable_requirement() {
    say "Signing so the Keychain recognises every reinstall"
    codesign --force --sign - \
        --preserve-metadata=identifier,entitlements,flags,runtime \
        --requirements "=designated => identifier \"$bundle_id\"" \
        "$built_app" >/dev/null 2>&1 || fail "codesign could not sign $built_app."
    local entitlements
    entitlements="$(codesign -d --entitlements - --xml "$built_app" 2>/dev/null)"
    local entitlement
    for entitlement in "${required_entitlements[@]}"; do
        [[ "$entitlements" == *"<key>com.apple.security.$entitlement</key>"* ]] \
            || fail "The signed app lost the com.apple.security.$entitlement entitlement."
    done
}

is_running() {
    [[ "$(osascript -e "application id \"$bundle_id\" is running" 2>/dev/null)" == "true" ]]
}

quit_running_app() {
    is_running || return 0
    say "Quitting the running Broadcast"
    osascript -e "tell application id \"$bundle_id\" to quit" >/dev/null 2>&1 || true
    local deadline=$((SECONDS + 10))
    while (( SECONDS < deadline )); do
        is_running || return 0
        sleep 0.2
    done
    fail "Broadcast is still running. Quit it from its menu and run this script again."
}

install_app() {
    say "Installing $installed_app"
    rm -rf "$staged_app"
    ditto "$built_app" "$staged_app" || fail "Could not copy Broadcast.app into $install_dir."
    rm -rf "$installed_app"
    mv "$staged_app" "$installed_app"
}

require_secrets
build_app
bundle_id="$(plist_value CFBundleIdentifier)"
sign_with_stable_requirement
quit_running_app
install_app
say "Opening Broadcast"
open "$installed_app"
