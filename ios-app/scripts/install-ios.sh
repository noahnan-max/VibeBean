#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."
usage() {
  echo 'Usage: DEVICE_ID=<iPhone-UDID> DEVELOPMENT_TEAM=<Apple-Team-ID> scripts/install-ios.sh [--launch]'
}
case "${1:-}" in
  --help|-h) usage; exit 0 ;;
  ""|--launch) ;;
  *) usage >&2; exit 2 ;;
esac
if [[ -z "${DEVICE_ID:-}" || -z "${DEVELOPMENT_TEAM:-}" || $# -gt 1 ]]; then usage >&2; exit 2; fi
derived="$PWD/.build/device"
"${XCODEGEN:-/opt/homebrew/bin/xcodegen}" generate
xcodebuild -project FrankBean.xcodeproj -scheme FrankBean -configuration Debug \
  -destination 'generic/platform=iOS' -derivedDataPath "$derived" \
  -allowProvisioningUpdates CODE_SIGN_STYLE=Automatic DEVELOPMENT_TEAM="$DEVELOPMENT_TEAM" build
app="$derived/Build/Products/Debug-iphoneos/FrankBean.app"
test -d "$app"
xcrun devicectl device install app --device "$DEVICE_ID" "$app"
if [[ "${1:-}" == "--launch" ]]; then
  xcrun devicectl device process launch --device "$DEVICE_ID" dev.noah.frankbean
fi
