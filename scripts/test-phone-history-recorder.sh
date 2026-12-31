#!/bin/bash
set -euo pipefail
root="$(cd "$(dirname "$0")/.." && pwd)"
work="$(mktemp -d "${TMPDIR:-/tmp}/dict-phone-history-tests.XXXXXX")"
trap 'rm -rf "$work"' EXIT
xcrun swiftc -swift-version 5 \
    "$root/iOS/Shared/PhoneHistoryRecorder.swift" \
    "$root/Tests/PhoneHistoryRecorderHarness.swift" \
    -o "$work/phone-history-tests"
"$work/phone-history-tests"
