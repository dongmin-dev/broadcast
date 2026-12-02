#!/bin/bash
set -euo pipefail

app_path="${1:?usage: verify-app.sh <path to Broadcast.app>}"
required_entitlements=(
  com.apple.security.app-sandbox
  com.apple.security.network.client
  com.apple.security.network.server
)
forbidden_entitlement=com.apple.security.get-task-allow

escaped_key_path() {
  printf '%s' "${1//./\\.}"
}

plist_value() {
  plutil -extract "$(escaped_key_path "$2")" raw -o - "$1" 2>/dev/null || true
}

plist_bool() {
  plutil -extract "$(escaped_key_path "$2")" raw -expect bool -o - "$1" 2>/dev/null || true
}

codesign --verify --deep --strict --verbose=2 "$app_path"

entitlements="$(mktemp)"
trap 'rm -f "$entitlements"' EXIT
codesign --display --entitlements - --xml "$app_path" > "$entitlements" 2>/dev/null

failed=0
for key in "${required_entitlements[@]}"; do
  if [ "$(plist_bool "$entitlements" "$key")" = "true" ]; then
    echo "Entitlement present: $key"
  else
    echo "::error title=Missing entitlement::$key is not the boolean true in the signed app."
    failed=1
  fi
done

if [ -n "$(plist_value "$entitlements" "$forbidden_entitlement")" ]; then
  echo "::error title=Debug entitlement present::$forbidden_entitlement must not be in a Release build."
  failed=1
fi

if [ -z "$(plist_value "$app_path/Contents/Info.plist" GoogleClientID)" ]; then
  echo "::error title=Client ID not embedded::GoogleClientID is empty in the built Info.plist."
  failed=1
fi

exit "$failed"
