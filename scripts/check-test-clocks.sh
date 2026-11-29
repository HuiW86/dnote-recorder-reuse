#!/usr/bin/env bash
# Retry tests must not race the clock: a test that needs a scheduled retry to fire uses
# RetryGate (SyncEngine.Hooks.retryWait) instead of short retryDelays. Only the long defaults
# (testOptions, syncOptions, OtherDeviceTests.options) may set retryDelays.
set -euo pipefail
cd "$(dirname "$0")/.."
hits=$(grep -rnE 'retryDelays *= *\[|retryDelays: *\[\.milliseconds' app/ReviveKit/Tests || true)
if [[ -n "$hits" ]]; then
  echo "check-test-clocks: a test shortens the retry delays to wait for a real timer:" >&2
  echo "$hits" >&2
  echo "Use RetryGate (app/ReviveKit/Tests/SyncEngineTests/SyncEngineTests.swift): pass gate.hooks" >&2
  echo "to the Harness and call gate.release() when the retry should fire." >&2
  exit 1
fi
echo "OK: test clock check passes"
