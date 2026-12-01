#!/bin/bash
set -uo pipefail

script_under_test="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/install.sh"
client_id="1234-test.apps.googleusercontent.com"
client_secret="GOCSPX-test-secret-value"
identity_hash="0123456789ABCDEF0123456789ABCDEF01234567"
failures=0

make_stub() {
    printf '#!/bin/bash\n%s\n' "$2" >"$sandbox/bin/$1"
    chmod +x "$sandbox/bin/$1"
}

set_up() {
    sandbox="$(mktemp -d)"
    repo="$sandbox/repo"
    mkdir -p "$repo/scripts" "$repo/Config" "$sandbox/bin" "$sandbox/Applications"
    cp "$script_under_test" "$repo/scripts/install.sh"
    calls="$sandbox/calls"
    : >"$calls"
    running_checks_left=0
    ignores_quit=false
    has_identity=true
    built_client_id="$client_id"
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
plutil -insert CFBundleIdentifier -string dev.dongmin.Broadcast \"\$app/Contents/Info.plist\"
plutil -insert GoogleClientID -string '$built_client_id' \"\$app/Contents/Info.plist\""
    make_stub codesign "
echo \"codesign \$*\" >>'$calls'
[[ \$1 == -d ]] && echo '<plist><dict><key>com.apple.security.app-sandbox</key><true/><key>com.apple.security.network.client</key><true/><key>com.apple.security.network.server</key><true/></dict></plist>'
exit 0"
    make_stub osascript "echo \"osascript \$*\" >>'$calls'"
    make_stub pgrep "
left=\$(cat '$sandbox/running')
(( left > 0 )) || exit 1
[[ $ignores_quit == true ]] || echo \$((left - 1)) >'$sandbox/running'
echo 4242"
    make_stub pkill "echo \"pkill \$*\" >>'$calls'; echo 0 >'$sandbox/running'"
    if [[ $has_identity == true ]]; then
        make_stub security "echo '  1) $identity_hash \"Apple Development: Owner (TEAM123456)\"'; echo '     1 valid identities found'"
    else
        make_stub security "echo '     0 valid identities found'"
    fi
    make_stub open "echo \"open \$*\" >>'$calls'"
    echo "$running_checks_left" >"$sandbox/running"
}

write_secrets() {
    printf '%s\n' "$@" >"$repo/Config/Secrets.xcconfig"
}

run_install() {
    output="$(PATH="$sandbox/bin:$PATH" BROADCAST_INSTALL_DIR="$sandbox/Applications" BROADCAST_QUIT_WAIT_SECONDS=1 bash "$repo/scripts/install.sh" 2>&1)"
    status=$?
}

tear_down() {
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

test_missing_secrets_fails_before_building() {
    set_up
    run_install
    check "missing secrets exits non-zero" test "$status" -ne 0
    check "missing secrets names the file" contains "$output" "Config/Secrets.xcconfig is missing"
    check "missing secrets points at the guide" contains "$output" "docs/google-oauth-setup.md"
    check "missing secrets does not build" lacks "$(cat "$calls")" "xcodebuild"
    tear_down
}

test_empty_client_id_fails() {
    set_up
    write_secrets "GOOGLE_CLIENT_ID =" "GOOGLE_CLIENT_SECRET = $client_secret"
    run_install
    check "empty client id exits non-zero" test "$status" -ne 0
    check "empty client id is reported" contains "$output" "GOOGLE_CLIENT_ID in Config/Secrets.xcconfig is empty"
    check "empty client id does not build" lacks "$(cat "$calls")" "xcodebuild"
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

test_installs_replaces_and_opens() {
    set_up
    running_checks_left=2
    write_stubs
    write_secrets "GOOGLE_CLIENT_ID = $client_id" "GOOGLE_CLIENT_SECRET = $client_secret"
    mkdir -p "$sandbox/Applications/Broadcast.app/Contents"
    echo old >"$sandbox/Applications/Broadcast.app/Contents/stale-file"
    run_install
    local log
    log="$(cat "$calls")"
    check "install succeeds" test "$status" -eq 0
    check "builds Release" contains "$log" "-configuration Release"
    check "builds into the git-ignored build folder" contains "$log" "-derivedDataPath $repo/build/install"
    check "signs with the Apple Development certificate" contains "$log" "codesign --force --sign $identity_hash --timestamp=none --preserve-metadata=identifier,entitlements,flags,runtime"
    check "says the sign-in survives updates" contains "$output" "your Google sign-in survives updates"
    check "asks the running app to quit without waiting for a reply" contains "$log" "ignoring application responses -e tell application id \"dev.dongmin.Broadcast\" to quit"
    check "does not force-stop an app that quit" lacks "$log" "pkill"
    check "installs the new app" test "$(cat "$sandbox/Applications/Broadcast.app/Contents/MacOS/Broadcast")" = new
    check "replaces the older copy" test ! -e "$sandbox/Applications/Broadcast.app/Contents/stale-file"
    check "leaves no staging copy" test ! -e "$sandbox/Applications/.Broadcast.app.installing"
    check "opens the installed app" contains "$log" "open $sandbox/Applications/Broadcast.app"
    check "never prints the client id" lacks "$output" "$client_id"
    check "never prints the client secret" lacks "$output" "$client_secret"
    tear_down
}

test_without_certificate_keeps_ad_hoc_signature_and_says_so() {
    set_up
    has_identity=false
    write_stubs
    write_secrets "GOOGLE_CLIENT_ID = $client_id" "GOOGLE_CLIENT_SECRET = $client_secret"
    run_install
    check "installs without a certificate" test "$status" -eq 0
    check "does not re-sign" lacks "$(cat "$calls")" "codesign --force"
    check "says the owner must sign in again after each update" contains "$output" "after each update you will have to sign in to Google again"
    tear_down
}

test_stops_an_app_that_ignores_quit() {
    set_up
    running_checks_left=1
    ignores_quit=true
    write_stubs
    write_secrets "GOOGLE_CLIENT_ID = $client_id" "GOOGLE_CLIENT_SECRET = $client_secret"
    run_install
    check "install succeeds after stopping the app" test "$status" -eq 0
    check "stops the app" contains "$(cat "$calls")" "pkill -TERM -f Broadcast\\.app/Contents/MacOS/Broadcast\$"
    tear_down
}

test_failed_promotion_restores_previous_app() {
    set_up
    write_secrets "GOOGLE_CLIENT_ID = $client_id" "GOOGLE_CLIENT_SECRET = $client_secret"
    make_stub mv "if [[ \$1 == *.installing ]]; then exit 1; fi; exec /bin/mv \"\$@\""
    mkdir -p "$sandbox/Applications/Broadcast.app/Contents"
    echo old >"$sandbox/Applications/Broadcast.app/Contents/marker"
    run_install
    check "failed promotion exits non-zero" test "$status" -ne 0
    check "failed promotion says the previous copy is back" contains "$output" "the previous copy is back"
    check "previous app is back in place" test -e "$sandbox/Applications/Broadcast.app/Contents/marker"
    tear_down
}

test_restores_app_left_by_interrupted_install() {
    set_up
    write_secrets "GOOGLE_CLIENT_ID ="
    mkdir -p "$sandbox/Applications/.Broadcast.app.previous/Contents"
    echo old >"$sandbox/Applications/.Broadcast.app.previous/Contents/marker"
    run_install
    check "interrupted install is restored" test -e "$sandbox/Applications/Broadcast.app/Contents/marker"
    tear_down
}

test_does_not_quit_when_not_running() {
    set_up
    write_secrets "GOOGLE_CLIENT_ID = $client_id" "GOOGLE_CLIENT_SECRET = $client_secret"
    run_install
    check "install succeeds when Broadcast is not running" test "$status" -eq 0
    check "does not send quit" lacks "$(cat "$calls")" "to quit"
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
    write_secrets "GOOGLE_CLIENT_ID = $client_id" "GOOGLE_CLIENT_SECRET = $client_secret"
    run_install
    check "unconfigured build exits non-zero" test "$status" -ne 0
    check "unconfigured build is reported" contains "$output" "The built app has no Google client ID"
    check "unconfigured build is not installed" test ! -e "$sandbox/Applications/Broadcast.app"
    tear_down
}

test_missing_secrets_fails_before_building
test_empty_client_id_fails
test_commented_client_id_fails
test_installs_replaces_and_opens
test_does_not_quit_when_not_running
test_without_certificate_keeps_ad_hoc_signature_and_says_so
test_stops_an_app_that_ignores_quit
test_failed_promotion_restores_previous_app
test_restores_app_left_by_interrupted_install
test_empty_secret_warns_without_failing
test_built_app_without_client_id_is_not_installed

if (( failures > 0 )); then
    printf '%d check(s) failed\n' "$failures"
    exit 1
fi
echo "All install.sh checks passed"
