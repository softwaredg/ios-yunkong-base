#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
dir="$(mktemp -d)"
trap 'rm -f "$dir/stability"; rmdir "$dir"' EXIT
xcrun --sdk macosx swiftc -swift-version 5 \
  PhoneBaseLocal/Control/TouchOwner.swift \
  PhoneBaseLocal/Net/WebSocketSession.swift \
  PhoneBaseLocal/Video/VideoStreamProfile.swift \
  PhoneBaseLocal/Service/ServeIntent.swift \
  PhoneBaseLocal/Service/UpdateSchedule.swift \
  PhoneBaseLocal/Service/UpdatePackageCheck.swift \
  tests/main.swift -o "$dir/stability"
"$dir/stability"
