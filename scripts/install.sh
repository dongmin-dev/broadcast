#!/bin/bash
set -euo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
secrets_file="$repo_root/Config/Secrets.xcconfig"
setup_guide="docs/google-oauth-setup.md"
derived_data="$repo_root/build/install"
built_app="$derived_data/Build/Products/Release/Broadcast.app"
bundle_id="dev.dongmin.Broadcast"
install_dir="${BROADCAST_INSTALL_DIR:-/Applications}"
installed_app="$install_dir/Broadcast.app"
lock_dir="$install_dir/.Broadcast.install.lock"
quit_wait_seconds="${BROADCAST_QUIT_WAIT_SECONDS:-10}"
required_entitlements=(app-sandbox network.client network.server)
staging_dir=""

say() { printf '==> %s\n' "$1"; }
warn() { printf 'install.sh: warning: %s\n' "$1" >&2; }
fail() { printf 'install.sh: %s\n' "$1" >&2; exit 1; }

xcconfig_value() {
    sed -nE "s/^[[:space:]]*$1[[:space:]]*=[[:space:]]*//p" "$secrets_file" | tail -n 1 | sed -E 's#[[:space:]]*(//.*)?$##'
}

bundle_identifier() {
    plutil -extract CFBundleIdentifier raw -o - "$1/Contents/Info.plist" 2>/dev/null
}

require_secrets() {
    [[ -f "$secrets_file" ]] || fail "Config/Secrets.xcconfig is missing. Copy Config/Secrets.example.xcconfig to Config/Secrets.xcconfig and set GOOGLE_CLIENT_ID and GOOGLE_CLIENT_SECRET as described in $setup_guide."
    [[ -n "$(xcconfig_value GOOGLE_CLIENT_ID)" ]] || fail "GOOGLE_CLIENT_ID in Config/Secrets.xcconfig is empty. Set it to your Desktop OAuth client ID as described in $setup_guide."
    [[ -n "$(xcconfig_value GOOGLE_CLIENT_SECRET)" ]] || warn "GOOGLE_CLIENT_SECRET in Config/Secrets.xcconfig is empty; Google will reject sign-in with invalid_client."
}

take_install_lock() {
    if ! mkdir "$lock_dir" 2>/dev/null; then
        [[ -d "$lock_dir" ]] && fail "Another install into $install_dir is running. If none is, remove $lock_dir and try again."
        mkdir "$lock_dir" 2>&1 | sed 's/^/install.sh: /' >&2 || true
        fail "Cannot write to $install_dir."
    fi
    trap 'rm -rf "$lock_dir" ${staging_dir:+"$staging_dir"}' EXIT
}

build_app() {
    say "Building Broadcast (Release)"
    xcodebuild -quiet \
        -project "$repo_root/Broadcast.xcodeproj" \
        -scheme Broadcast \
        -configuration Release \
        -destination 'platform=macOS' \
        -derivedDataPath "$derived_data" \
        CODE_SIGN_INJECT_BASE_ENTITLEMENTS=NO \
        build || fail "xcodebuild failed; see its errors above."
    [[ -d "$built_app" ]] || fail "xcodebuild finished but $built_app is missing."
    [[ -n "$(plutil -extract GoogleClientID raw -o - "$built_app/Contents/Info.plist" 2>/dev/null)" ]] \
        || fail "The built app has no Google client ID. Check Config/Secrets.xcconfig against $setup_guide."
    [[ "$(bundle_identifier "$built_app")" == "$bundle_id" ]] \
        || fail "The built app's bundle identifier is not $bundle_id. Remove local overrides of PRODUCT_BUNDLE_IDENTIFIER and run this script again."
}

require_replaceable_install() {
    [[ -e "$installed_app" ]] || return 0
    [[ "$(bundle_identifier "$installed_app")" == "$bundle_id" ]] \
        || fail "$installed_app is not Broadcast ($bundle_id), or its bundle identifier cannot be read. Move it away yourself and run this script again."
}

apple_development_identities() {
    security find-identity -v -p codesigning 2>/dev/null \
        | sed -nE 's/^[[:space:]]*[0-9]+\) ([0-9A-F]{40}) "(Apple Development: .*)"$/\1 \2/p'
}

installed_signer() {
    [[ -e "$installed_app" ]] || return 0
    codesign -dvv "$installed_app" 2>&1 | sed -n 's/^Authority=\(Apple Development: .*\)$/\1/p' | head -n 1
}

signing_identity() {
    local identities previous
    identities="$(apple_development_identities)"
    previous="$(installed_signer)"
    if [[ -n "$previous" ]]; then
        local matching
        matching="$(awk -v name="$previous" '{ hash = $1; $1 = ""; if (substr($0, 2) == name) { print hash; exit } }' <<<"$identities")"
        if [[ -n "$matching" ]]; then
            echo "$matching"
            return
        fi
        warn "The installed Broadcast was signed by \"$previous\", which is not in your keychain. This update is signed differently, so you will have to sign in to Google again."
    fi
    awk 'NR == 1 { print $1 }' <<<"$identities"
}

has_enabled_entitlement() {
    local key="com\\.apple\\.security\\.${1//./\\.}"
    [[ "$(plutil -type "$key" - <<<"$2" 2>/dev/null)" == bool ]] \
        && [[ "$(plutil -extract "$key" raw -o - - <<<"$2" 2>/dev/null)" == true ]]
}

sign_app() {
    local identity
    identity="$(signing_identity)"
    if [[ -n "$identity" ]]; then
        say "Signing with your Apple Development certificate, so your Google sign-in survives updates"
        codesign --force --sign "$identity" --timestamp=none \
            --preserve-metadata=identifier,entitlements,flags,runtime \
            "$built_app" >/dev/null 2>&1 || fail "codesign could not sign $built_app with your Apple Development certificate."
    else
        warn "No Apple Development certificate in your keychain, so Broadcast keeps its ad hoc signature. macOS ties the saved Google sign-in to that signature, which changes with every build: after each update you will have to sign in to Google again. See README.md (Install) to avoid this."
    fi
    local entitlements entitlement
    entitlements="$(codesign -d --entitlements - --xml "$built_app" 2>/dev/null)"
    for entitlement in "${required_entitlements[@]}"; do
        has_enabled_entitlement "$entitlement" "$entitlements" \
            || fail "The signed app does not enable com.apple.security.$entitlement (it must be boolean true)."
    done
    ! has_enabled_entitlement get-task-allow "$entitlements" \
        || fail "The signed app still allows debugger access (com.apple.security.get-task-allow)."
}

broadcast_pids() {
    local pid executable
    for pid in $(pgrep -x Broadcast || true); do
        executable="$(LC_ALL=en_US.UTF-8 ps -o comm= -p "$pid" 2>/dev/null || true)"
        [[ "$executable" == */Contents/MacOS/Broadcast ]] || continue
        [[ "$(bundle_identifier "${executable%/Contents/MacOS/Broadcast}")" == "$bundle_id" ]] && echo "$pid"
    done
    return 0
}

wait_until_quit() {
    local deadline=$((SECONDS + quit_wait_seconds))
    while [[ -n "$(broadcast_pids)" ]]; do
        (( SECONDS < deadline )) || return 1
        sleep 0.2
    done
}

quit_running_app() {
    [[ -n "$(broadcast_pids)" ]] || return 0
    say "Quitting the running Broadcast"
    osascript -e "ignoring application responses" -e "tell application id \"$bundle_id\" to quit" -e "end ignoring" >/dev/null 2>&1 &
    wait_until_quit && return 0
    say "Broadcast did not quit when asked; stopping it"
    local pid
    for pid in $(broadcast_pids); do kill -TERM "$pid" 2>/dev/null || true; done
    wait_until_quit || fail "Broadcast is still running. Quit it from its menu and run this script again."
}

install_app() {
    say "Installing $installed_app"
    staging_dir="$(mktemp -d "$install_dir/.Broadcast.staging.XXXXXX")" || fail "Cannot write to $install_dir."
    ditto "$built_app" "$staging_dir/Broadcast.app" || fail "Could not copy Broadcast.app into $install_dir."
    if [[ -e "$installed_app" ]]; then
        require_replaceable_install
        trash "$installed_app" || fail "Could not move the old Broadcast.app to the Trash; it is unchanged."
    fi
    mv "$staging_dir/Broadcast.app" "$installed_app" \
        || fail "Could not put the new Broadcast.app in place. The previous copy is in the Trash; put it back from there."
}

require_secrets
take_install_lock
build_app
require_replaceable_install
sign_app
quit_running_app
install_app
say "Opening Broadcast"
open "$installed_app"
