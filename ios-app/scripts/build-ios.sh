#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."
"${XCODEGEN:-/opt/homebrew/bin/xcodegen}" generate
xcodebuild -project FrankBean.xcodeproj -scheme FrankBean \
  -destination 'generic/platform=iOS' -derivedDataPath "$PWD/.build/ios" \
  CODE_SIGNING_ALLOWED=NO build
