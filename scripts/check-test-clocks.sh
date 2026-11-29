#!/usr/bin/env bash
# Retry tests must not race the clock: a test that needs a scheduled retry to fire uses
# RetryGate (SyncEngine.Hooks.retryWait) instead of short retryDelays. Every mention of
# retryDelays in the tests must be one of the long defaults below, or read one of them.
set -euo pipefail
cd "$(dirname "$0")/.."
long='retryDelays: \[\.seconds\(60\), \.seconds\(60\), \.seconds\(60\)\]'
allowed="($long|testOptions\.retryDelays)"
hits=$(grep -rnE 'retryDelays' app/ReviveKit/Tests --include='*.swift' | grep -vE "$allowed" || true)
if [[ -n "$hits" ]]; then
  echo "check-test-clocks: a test sets its own retry delays, so it would wait for a real timer:" >&2
  echo "$hits" >&2
  echo "Use RetryGate (app/ReviveKit/Tests/SyncEngineTests/SyncEngineTests.swift): pass gate.hooks" >&2
  echo "to the Harness, wait for gate.waiting, then call gate.release() when the retry should fire." >&2
  exit 1
fi
echo "OK: test clock check passes"
