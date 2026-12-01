#!/bin/bash
set -uo pipefail

script_under_test="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/install.sh"
bundle_id="dev.dongmin.Broadcast"
client_id="1234-test.apps.googleusercontent.com"
client_secret="GOCSPX-test-secret-value"
identity_hash="0123456789ABCDEF0123456789ABCDEF01234567"
other_identity_hash="89ABCDEF0123456789ABCDEF0123456789ABCDEF"
sandbox_entitlement="<key>com.apple.security.app-sandbox</key><true/>"
client_entitlement="<key>com.apple.security.network.client</key><true/>"
server_entitlement="<key>com.apple.security.network.server</key><true/>"
debugger_entitlement="<key>com.apple.security.get-task-allow</key><true/>"
failures=0

make_stub() {
    printf '#!/bin/bash\n%s\n' "$2" >"$sandbox/bin/$1"
    chmod +x "$sandbox/bin/$1"
}

make_bundle() {
    mkdir -p "$1/Contents/MacOS"
    echo "$3" >"$1/Contents/MacOS/Broadcast"
    plutil -create xml1 "$1/Contents/Info.plist"
    plutil -insert CFBundleIdentifier -string "$2" "$1/Contents/Info.plist"
}

set_up() {
    sandbox="$(mktemp -d)"
    repo="$sandbox/repo"
    apps="$sandbox/Applications"
    mkdir -p "$repo/scripts" "$repo/Config" "$sandbox/bin" "$apps" "$sandbox/Trash"
    cp "$script_under_test" "$repo/scripts/install.sh"
    calls="$sandbox/calls"
    : >"$calls"
    fake_pid=""
    obeys_quit=true
    has_identity=true
    installed_authority=""
    entitlements="$sandbox_entitlement$client_entitlement$server_entitlement"
    built_client_id="$client_id"
    built_bundle_id="$bundle_id"
    write_stubs
}

write_stubs() {
    make_stub xcodebuild "
echo \"xcodebuild \$*\" >>'$calls'
while [[ \$# -gt 0 ]]; do [[ \$1 == -derivedDataPath ]] && dd=\$2; shift; done
app=\"\$dd/Build/Products/Release/Broadcast.app\"
mkdir -p \"\$app/Contents/MacOS\"
echo new >\"\$app/Contents/MacOS/Broadcast\"
plutil -create xml1 \"\$app/Contents/Info.plist\"
plutil -insert CFBundleIdentifier -string $built_bundle_id \"\$app/Contents/Info.plist\"
plutil -insert GoogleClientID -string '$built_client_id' \"\$app/Contents/Info.plist\""
    make_stub codesign "
echo \"codesign \$*\" >>'$calls'
[[ \$1 == -d ]] && echo '<plist><dict>$entitlements</dict></plist>'
[[ \$1 == -dvv && -n '$installed_authority' ]] && echo 'Authority=$installed_authority' >&2
exit 0"
    if [[ $has_identity == true ]]; then
        make_stub security "echo '  1) $other_identity_hash \"Apple Development: Other (OTHER12345)\"'; echo '  2) $identity_hash \"Apple Development: Owner (TEAM123456)\"'"
    else
        make_stub security "echo '     0 valid identities found'"
    fi
    make_stub pgrep "[[ -n \"$fake_pid\" ]] && kill -0 $fake_pid 2>/dev/null && echo $fake_pid; exit 0"
    make_stub ps "[[ \${*: -1} == \"$fake_pid\" ]] && echo '$sandbox/Running/Broadcast.app/Contents/MacOS/Broadcast'; exit 0"
    make_stub osascript "echo \"osascript \$*\" >>'$calls'; [[ $obeys_quit == true && -n \"$fake_pid\" ]] && kill $fake_pid; exit 0"
    make_stub trash "echo \"trash \$*\" >>'$calls'; /bin/mv \"\$1\" '$sandbox/Trash/'"
    make_stub open "echo \"open \$*\" >>'$calls'"
}

start_running_app() {
    make_bundle "$sandbox/Running/Broadcast.app" "$1" running
    fake_pid="$(bash -c 'sleep 300 >/dev/null 2>&1 & echo $!')"
    write_stubs
}

is_alive() { kill -0 "$1" 2>/dev/null; }

write_secrets() {
    printf '%s\n' "$@" >"$repo/Config/Secrets.xcconfig"
}

write_valid_secrets() {
    write_secrets "GOOGLE_CLIENT_ID = $client_id" "GOOGLE_CLIENT_SECRET = $client_secret"
}

run_install() {
    output="$(PATH="$sandbox/bin:$PATH" BROADCAST_INSTALL_DIR="$apps" BROADCAST_QUIT_WAIT_SECONDS=1 bash "$repo/scripts/install.sh" 2>&1)"
    status=$?
    log="$(cat "$calls")"
}

tear_down() {
    [[ -n "$fake_pid" ]] && kill "$fake_pid" 2>/dev/null
    rm -rf "$sandbox"
}

check() {
    local description=$1
    shift
    if ! "$@"; then
        printf 'FAIL: %s\n' "$description"
        printf '%s\n' "$output" | sed 's/^/    /'
        failures=$((failures + 1))
    fi
}

contains() { [[ "$1" == *"$2"* ]]; }
lacks() { [[ "$1" != *"$2"* ]]; }
installed_marker() { cat "$apps/Broadcast.app/Contents/MacOS/Broadcast" 2>/dev/null; }

test_missing_secrets_fails_before_building() {
    set_up
    run_install
    check "missing secrets exits non-zero" test "$status" -ne 0
    check "missing secrets names the file" contains "$output" "Config/Secrets.xcconfig is missing"
    check "missing secrets points at the guide" contains "$output" "docs/google-oauth-setup.md"
    check "missing secrets does not build" lacks "$log" "xcodebuild"
    tear_down
}

test_empty_client_id_fails() {
    set_up
    write_secrets "GOOGLE_CLIENT_ID =" "GOOGLE_CLIENT_SECRET = $client_secret"
    run_install
    check "empty client id exits non-zero" test "$status" -ne 0
    check "empty client id is reported" contains "$output" "GOOGLE_CLIENT_ID in Config/Secrets.xcconfig is empty"
    check "empty client id does not build" lacks "$log" "xcodebuild"
    check "empty client id never prints the secret" lacks "$output" "$client_secret"
    tear_down
}

test_commented_client_id_fails() {
    set_up
    write_secrets "// GOOGLE_CLIENT_ID = $client_id" "GOOGLE_CLIENT_SECRET = $client_secret"
    run_install
    check "commented client id exits non-zero" test "$status" -ne 0
    check "commented client id never prints the id" lacks "$output" "$client_id"
    tear_down
}

test_updates_running_broadcast() {
    set_up
    write_valid_secrets
    make_bundle "$apps/Broadcast.app" "$bundle_id" old
    installed_authority="Apple Development: Owner (TEAM123456)"
    start_running_app "$bundle_id"
    run_install
    check "update succeeds" test "$status" -eq 0
    check "builds Release without Xcode's debugger entitlement" contains "$log" "-configuration Release -destination platform=macOS -derivedDataPath $repo/build/install CODE_SIGN_INJECT_BASE_ENTITLEMENTS=NO build"
    check "signs with the certificate that signed the installed app" contains "$log" "codesign --force --sign $identity_hash --timestamp=none --preserve-metadata=identifier,entitlements,flags,runtime"
    check "says the sign-in survives updates" contains "$output" "your Google sign-in survives updates"
    check "asks Broadcast to quit without waiting for a reply" contains "$log" "ignoring application responses -e tell application id \"$bundle_id\" to quit"
    check "Broadcast has quit" bash -c "! kill -0 $fake_pid 2>/dev/null"
    check "installs the new app" test "$(installed_marker)" = new
    check "moves the old app to the Trash" test "$(cat "$sandbox/Trash/Broadcast.app/Contents/MacOS/Broadcast")" = old
    check "removes the lock and staging folder" test -z "$(find "$apps" -mindepth 1 -maxdepth 1 ! -name Broadcast.app)"
    check "opens the installed app" contains "$log" "open $apps/Broadcast.app"
    check "never prints the client id" lacks "$output" "$client_id"
    check "never prints the client secret" lacks "$output" "$client_secret"
    tear_down
}

test_first_install_does_not_quit_or_trash() {
    set_up
    write_valid_secrets
    run_install
    check "first install succeeds" test "$status" -eq 0
    check "first install does not send quit" lacks "$log" "to quit"
    check "first install trashes nothing" lacks "$log" "trash"
    check "first install installs the app" test "$(installed_marker)" = new
    tear_down
}

test_without_certificate_keeps_ad_hoc_signature_and_says_so() {
    set_up
    has_identity=false
    write_stubs
    write_valid_secrets
    run_install
    check "installs without a certificate" test "$status" -eq 0
    check "does not re-sign" lacks "$log" "codesign --force"
    check "says the owner must sign in again after each update" contains "$output" "after each update you will have to sign in to Google again"
    tear_down
}

test_stops_broadcast_that_ignores_quit() {
    set_up
    obeys_quit=false
    write_valid_secrets
    start_running_app "$bundle_id"
    run_install
    check "install succeeds after stopping Broadcast" test "$status" -eq 0
    check "says it stopped Broadcast" contains "$output" "Broadcast did not quit when asked; stopping it"
    check "Broadcast was stopped" bash -c "! kill -0 $fake_pid 2>/dev/null"
    tear_down
}

test_leaves_other_processes_named_broadcast_alone() {
    set_up
    obeys_quit=false
    write_valid_secrets
    start_running_app "com.example.OtherBroadcast"
    run_install
    check "install succeeds next to another Broadcast process" test "$status" -eq 0
    check "does not ask the other process to quit" lacks "$log" "to quit"
    check "the other process keeps running" is_alive "$fake_pid"
    tear_down
}

test_refuses_to_replace_another_app() {
    set_up
    write_valid_secrets
    make_bundle "$apps/Broadcast.app" "com.example.Other" other
    run_install
    check "another app exits non-zero" test "$status" -ne 0
    check "another app is reported" contains "$output" "is not Broadcast ($bundle_id)"
    check "another app is left in place" test "$(installed_marker)" = other
    check "another app is not trashed" lacks "$log" "trash"
    tear_down
}

test_refuses_to_replace_an_unreadable_app() {
    set_up
    write_valid_secrets
    mkdir -p "$apps/Broadcast.app/Contents"
    run_install
    check "unreadable app exits non-zero" test "$status" -ne 0
    check "unreadable app is left in place" test -d "$apps/Broadcast.app/Contents"
    check "unreadable app is not trashed" lacks "$log" "trash"
    tear_down
}

test_refuses_a_build_that_allows_debugging() {
    set_up
    entitlements="$debugger_entitlement$sandbox_entitlement$client_entitlement$server_entitlement"
    write_stubs
    write_valid_secrets
    run_install
    check "debuggable build exits non-zero" test "$status" -ne 0
    check "debuggable build is reported" contains "$output" "com.apple.security.get-task-allow"
    check "debuggable build is not installed" test ! -e "$apps/Broadcast.app"
    tear_down
}

test_first_install_signs_with_first_certificate() {
    set_up
    write_valid_secrets
    run_install
    check "first install signs with the first certificate" contains "$log" "codesign --force --sign $other_identity_hash"
    tear_down
}

test_warns_when_installed_signer_is_missing() {
    set_up
    installed_authority="Apple Development: Gone (GONE123456)"
    write_stubs
    write_valid_secrets
    make_bundle "$apps/Broadcast.app" "$bundle_id" old
    run_install
    check "missing signer still installs" test "$status" -eq 0
    check "missing signer warns about signing in again" contains "$output" "is not in your keychain. This update is signed differently, so you will have to sign in to Google again"
    tear_down
}

test_refuses_a_build_with_another_bundle_identifier() {
    set_up
    built_bundle_id="com.example.Other"
    write_stubs
    write_valid_secrets
    make_bundle "$apps/Broadcast.app" "com.example.Other" other
    run_install
    check "wrong build identifier exits non-zero" test "$status" -ne 0
    check "wrong build identifier is reported" contains "$output" "bundle identifier is not $bundle_id"
    check "wrong build identifier leaves the other app" test "$(installed_marker)" = other
    tear_down
}

test_refuses_a_build_with_a_disabled_entitlement() {
    set_up
    entitlements="$sandbox_entitlement$client_entitlement<key>com.apple.security.network.server</key><false/>"
    write_stubs
    write_valid_secrets
    run_install
    check "disabled entitlement exits non-zero" test "$status" -ne 0
    check "disabled entitlement is reported" contains "$output" "does not enable com.apple.security.network.server"
    check "disabled entitlement is not installed" test ! -e "$apps/Broadcast.app"
    tear_down
}

test_rechecks_destination_before_trashing() {
    set_up
    write_valid_secrets
    make_stub ditto "/usr/bin/ditto \"\$@\" && mkdir -p '$apps/Broadcast.app/Contents/MacOS' && echo other >'$apps/Broadcast.app/Contents/MacOS/Broadcast' && plutil -create xml1 '$apps/Broadcast.app/Contents/Info.plist' && plutil -insert CFBundleIdentifier -string com.example.Other '$apps/Broadcast.app/Contents/Info.plist'"
    run_install
    check "late arrival exits non-zero" test "$status" -ne 0
    check "late arrival is not trashed" lacks "$log" "trash"
    check "late arrival is left in place" test "$(installed_marker)" = other
    tear_down
}

test_reports_unwritable_destination() {
    set_up
    write_valid_secrets
    chmod a-w "$apps"
    run_install
    chmod u+w "$apps"
    check "unwritable destination exits non-zero" test "$status" -ne 0
    check "unwritable destination is reported" contains "$output" "Cannot write to $apps"
    check "unwritable destination is not called a running install" lacks "$output" "Another install"
    tear_down
}

test_refuses_to_run_while_another_install_holds_the_lock() {
    set_up
    write_valid_secrets
    mkdir "$apps/.Broadcast.install.lock"
    run_install
    check "locked install exits non-zero" test "$status" -ne 0
    check "locked install is reported" contains "$output" "Another install into $apps is running"
    check "locked install does not build" lacks "$log" "xcodebuild"
    check "locked install keeps the other run's lock" test -d "$apps/.Broadcast.install.lock"
    tear_down
}

test_failed_trash_leaves_old_app() {
    set_up
    write_valid_secrets
    make_bundle "$apps/Broadcast.app" "$bundle_id" old
    make_stub trash "exit 1"
    run_install
    check "failed trash exits non-zero" test "$status" -ne 0
    check "failed trash keeps the old app" test "$(installed_marker)" = old
    tear_down
}

test_failed_promotion_points_at_trash() {
    set_up
    write_valid_secrets
    make_bundle "$apps/Broadcast.app" "$bundle_id" old
    make_stub mv "exit 1"
    run_install
    check "failed promotion exits non-zero" test "$status" -ne 0
    check "failed promotion points at the Trash" contains "$output" "The previous copy is in the Trash"
    check "old copy is in the Trash" test -d "$sandbox/Trash/Broadcast.app"
    tear_down
}

test_empty_secret_warns_without_failing() {
    set_up
    write_secrets "GOOGLE_CLIENT_ID = $client_id" "GOOGLE_CLIENT_SECRET ="
    run_install
    check "empty secret still installs" test "$status" -eq 0
    check "empty secret warns" contains "$output" "GOOGLE_CLIENT_SECRET in Config/Secrets.xcconfig is empty"
    tear_down
}

test_built_app_without_client_id_is_not_installed() {
    set_up
    built_client_id=""
    write_stubs
    write_valid_secrets
    run_install
    check "unconfigured build exits non-zero" test "$status" -ne 0
    check "unconfigured build is reported" contains "$output" "The built app has no Google client ID"
    check "unconfigured build is not installed" test ! -e "$apps/Broadcast.app"
    tear_down
}

test_missing_secrets_fails_before_building
test_empty_client_id_fails
test_commented_client_id_fails
test_updates_running_broadcast
test_first_install_does_not_quit_or_trash
test_without_certificate_keeps_ad_hoc_signature_and_says_so
test_stops_broadcast_that_ignores_quit
test_leaves_other_processes_named_broadcast_alone
test_refuses_to_replace_another_app
test_refuses_to_replace_an_unreadable_app
test_refuses_a_build_that_allows_debugging
test_refuses_to_run_while_another_install_holds_the_lock
test_first_install_signs_with_first_certificate
test_warns_when_installed_signer_is_missing
test_refuses_a_build_with_another_bundle_identifier
test_refuses_a_build_with_a_disabled_entitlement
test_rechecks_destination_before_trashing
test_reports_unwritable_destination
test_failed_trash_leaves_old_app
test_failed_promotion_points_at_trash
test_empty_secret_warns_without_failing
test_built_app_without_client_id_is_not_installed

if (( failures > 0 )); then
    printf '%d check(s) failed\n' "$failures"
    exit 1
fi
echo "All install.sh checks passed"
