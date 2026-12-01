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
previous_app="$install_dir/.Broadcast.app.previous"
app_process_pattern='Broadcast\.app/Contents/MacOS/Broadcast$'
quit_wait_seconds="${BROADCAST_QUIT_WAIT_SECONDS:-10}"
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

restore_interrupted_install() {
    if [[ ! -e "$installed_app" && -d "$previous_app" ]]; then
        say "Restoring the Broadcast.app left by an interrupted install"
        mv "$previous_app" "$installed_app"
    fi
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

apple_development_identity() {
    security find-identity -v -p codesigning 2>/dev/null \
        | sed -nE 's/^[[:space:]]*[0-9]+\) ([0-9A-F]{40}) "Apple Development: .*"$/\1/p' \
        | head -n 1
}

sign_app() {
    local identity
    identity="$(apple_development_identity)"
    if [[ -n "$identity" ]]; then
        say "Signing with your Apple Development certificate, so your Google sign-in survives updates"
        codesign --force --sign "$identity" --timestamp=none \
            --preserve-metadata=identifier,entitlements,flags,runtime \
            "$built_app" >/dev/null 2>&1 || fail "codesign could not sign $built_app with your Apple Development certificate."
    else
        warn "No Apple Development certificate in your keychain, so Broadcast keeps its ad hoc signature. macOS ties the saved Google sign-in to that signature, which changes with every build: after each update you will have to sign in to Google again. See README.md (Install) to avoid this."
    fi
    local entitlements
    entitlements="$(codesign -d --entitlements - --xml "$built_app" 2>/dev/null)"
    local entitlement
    for entitlement in "${required_entitlements[@]}"; do
        [[ "$entitlements" == *"<key>com.apple.security.$entitlement</key>"* ]] \
            || fail "The signed app lacks the com.apple.security.$entitlement entitlement."
    done
}

is_running() {
    pgrep -f "$app_process_pattern" >/dev/null 2>&1
}

wait_until_quit() {
    local deadline=$((SECONDS + quit_wait_seconds))
    while (( SECONDS < deadline )); do
        is_running || return 0
        sleep 0.2
    done
    ! is_running
}

quit_running_app() {
    is_running || return 0
    say "Quitting the running Broadcast"
    osascript -e "ignoring application responses" -e "tell application id \"$bundle_id\" to quit" -e "end ignoring" >/dev/null 2>&1 &
    wait_until_quit && return 0
    say "Broadcast did not quit when asked; stopping it"
    pkill -TERM -f "$app_process_pattern" >/dev/null 2>&1 || true
    wait_until_quit || fail "Broadcast is still running. Quit it from its menu and run this script again."
}

install_app() {
    say "Installing $installed_app"
    rm -rf "$staged_app" "$previous_app"
    ditto "$built_app" "$staged_app" || fail "Could not copy Broadcast.app into $install_dir."
    if [[ -e "$installed_app" ]]; then
        mv "$installed_app" "$previous_app" || fail "Could not move the installed Broadcast.app aside; it is unchanged."
    fi
    if ! mv "$staged_app" "$installed_app"; then
        [[ -d "$previous_app" ]] && mv "$previous_app" "$installed_app"
        fail "Could not put the new Broadcast.app in place; the previous copy is back."
    fi
    rm -rf "$previous_app"
}

restore_interrupted_install
require_secrets
build_app
bundle_id="$(plist_value CFBundleIdentifier)"
sign_app
quit_running_app
install_app
say "Opening Broadcast"
open "$installed_app"
