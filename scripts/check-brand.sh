#!/usr/bin/env bash
# Brand & shell-metadata guard for mac-beanpod (闻笺 Mac).
# Prevents legacy brand names ("豆仓", "BeanPod") from leaking back into
# user-facing Swift copy, String Catalogs, or Info.plist metadata, and
# guards against shipping debug CommandMenus outside #if DEBUG.
set -euo pipefail

cd "$(dirname "$0")/.."
fail=0

# 1. User-facing Swift strings (ignore comment-only lines and exact internal symbols/paths).
swift_hits=$(
  grep -rnE '豆仓|BeanPod' mac-beanpod/App mac-beanpod/Shared --include='*.swift' \
    | grep -vE ':[0-9]+:[[:space:]]*//' \
    | grep -vE 'struct BeanPodApp:|BeanPod/Models/|Notification\.Name\("BeanPodOpenRecording"\)' \
    || true
)
if [[ -n "$swift_hits" ]]; then
  echo "check-brand: legacy brand string found in user-facing Swift code:"
  echo "$swift_hits"
  fail=1
fi

# 2. String Catalogs (InfoPlist.xcstrings & Localizable.xcstrings).
xc_hits=$(
  grep -rnE '豆仓|BeanPod' mac-beanpod/App/InfoPlist.xcstrings mac-beanpod/App/Localizable.xcstrings || true
)
if [[ -n "$xc_hits" ]]; then
  echo "check-brand: legacy brand string found in String Catalogs:"
  echo "$xc_hits" | head -n 20
  fail=1
fi

# 3. macOS app shell metadata: CFBundleName & CFBundleDisplayName must be explicitly set to 闻笺.
if ! grep -qE '^[[:space:]]*CFBundleName:[[:space:]]*闻笺$' mac-beanpod/project.yml; then
  echo "check-brand: mac-beanpod/project.yml must set CFBundleName: 闻笺 (otherwise macOS menu bar falls back to PRODUCT_NAME)"
  fail=1
fi
if ! grep -qE '^[[:space:]]*CFBundleDisplayName:[[:space:]]*闻笺$' mac-beanpod/project.yml; then
  echo "check-brand: mac-beanpod/project.yml must set CFBundleDisplayName: 闻笺"
  fail=1
fi

# 4. Debug menu must never exist outside #if DEBUG.
if grep -qE 'CommandMenu\("小豆"\)' mac-beanpod/App/BeanPodApp.swift; then
  echo "check-brand: legacy CommandMenu(\"小豆\") found in BeanPodApp.swift"
  fail=1
fi

if [[ "$fail" -ne 0 ]]; then
  exit 1
fi
echo "check-brand: ok"
