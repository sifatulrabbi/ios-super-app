#!/bin/bash
# Builds the app's Release configuration for the iOS Simulator and checks that the built Info.plist carries a real
# APIHostname and WorkOSClientID. The app reads both at launch and stops with fatalError when one is missing or still holds
# an unexpanded "$(...)" build setting (AppConfiguration.value), which a successful compile does not catch (ISA-66).
# It also checks that App Transport Security is loosened only for web content (the Browser, ISA-74): the
# NSAppTransportSecurity dictionary must be exactly {"NSAllowsArbitraryLoadsInWebContent": true}.
#
# Usage: check-release-config.sh <derived-data-path> [extra xcodebuild arguments...]
# Exit status: 0 when every check passes, 1 when a key is missing, unexpanded, or ATS is loosened differently, 2 on a
# usage or build failure.
set -u

if [ $# -lt 1 ]; then
  echo "usage: $0 <derived-data-path> [extra xcodebuild arguments...]" >&2
  exit 2
fi
derived_data="$1"; shift

project_dir="$(cd "$(dirname "$0")/.." && pwd)"
log="$derived_data/check-release-config.log"
mkdir -p "$derived_data"

echo "Building Release for the iOS Simulator into $derived_data"
# SwiftTerm has a build plugin, which xcodebuild refuses until it was trusted in Xcode on this Mac.
if ! xcodebuild build \
  -project "$project_dir/iossuperapp.xcodeproj" \
  -scheme iossuperapp \
  -configuration Release \
  -destination 'generic/platform=iOS Simulator' \
  -derivedDataPath "$derived_data" \
  -skipPackagePluginValidation \
  "$@" > "$log" 2>&1; then
  grep -E "error:" "$log" | head -20
  echo "FAIL: the Release build failed; full log: $log"
  exit 2
fi

plist="$derived_data/Build/Products/Release-iphonesimulator/iossuperapp.app/Info.plist"
if [ ! -f "$plist" ]; then
  echo "FAIL: no built Info.plist at $plist"
  exit 2
fi

status=0
for key in APIHostname WorkOSClientID; do
  value=$(/usr/libexec/PlistBuddy -c "Print :$key" "$plist" 2>/dev/null)
  if [ -z "$value" ]; then
    echo "FAIL: $key is missing or empty"
    status=1
  elif [[ "$value" == *'$('* ]]; then
    echo "FAIL: $key is unexpanded: $value"
    status=1
  else
    echo "ok: $key = $value"
  fi
done

ats=$(plutil -extract NSAppTransportSecurity json -o - "$plist" 2>/dev/null)
if [ "$ats" = '{"NSAllowsArbitraryLoadsInWebContent":true}' ]; then
  echo "ok: NSAppTransportSecurity = $ats"
else
  echo "FAIL: NSAppTransportSecurity must allow arbitrary loads in web content only; it is: ${ats:-missing}"
  status=1
fi

if [ "$status" -eq 0 ]; then
  echo "PASS: the Release Info.plist has its configuration"
fi
exit "$status"
