#!/usr/bin/env bash
# Brand, shell-metadata & debug-menu guard for mac-beanpod (闻笺 Mac).
# Prevents legacy brand names ("豆仓", "BeanPod") from leaking back into
# user-facing Swift copy, String Catalogs, or Info.plist metadata, and
# verifies that every debug/preview CommandMenu is strictly enclosed in #if DEBUG.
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

# 4. Every debug/preview CommandMenu must be enclosed in an active #if DEBUG block,
#    and the legacy CommandMenu("小豆") must never return.
if ! python3 - <<'PY'
import pathlib, re, sys

debug_menu_names = re.compile(r'CommandMenu\(\s*"(Debug|小豆|调试|预览)"\s*\)')
any_command_menu = re.compile(r'CommandMenu\s*\(')
preview_markers = re.compile(r'看看：|mascotPreview|showPreview|notch\.preview|offerKeep\(')
if_re = re.compile(r'^\s*#if\s+(.+)$')
elif_re = re.compile(r'^\s*#elseif\s+(.+)$')
else_re = re.compile(r'^\s*#else\b')
endif_re = re.compile(r'^\s*#endif\b')

def cond_is_debug(expr: str) -> bool:
    return bool(re.search(r'\bDEBUG\b', expr)) and not re.search(r'!\s*DEBUG\b', expr)

errors = []
for path in sorted(pathlib.Path("mac-beanpod/App").rglob("*.swift")):
    lines = path.read_text().splitlines()
    # Stack entries: [is_debug_active_branch]
    stack = []
    # Track CommandMenu blocks by brace depth
    in_menu = False
    menu_start = 0
    menu_in_debug = False
    menu_brace_depth = 0
    menu_lines = []

    for lineno, line in enumerate(lines, 1):
        stripped = line.lstrip()
        if stripped.startswith("//"):
            continue
        if m := if_re.match(line):
            stack.append(cond_is_debug(m.group(1)))
            continue
        if m := elif_re.match(line):
            if stack:
                stack[-1] = cond_is_debug(m.group(1))
            continue
        if else_re.match(line):
            if stack:
                stack[-1] = False
            continue
        if endif_re.match(line):
            if stack:
                stack.pop()
            continue

        active_debug = any(stack)
        if 'CommandMenu("小豆")' in line:
            errors.append(f"{path}:{lineno}: legacy CommandMenu(\"小豆\") is forbidden")
        if debug_menu_names.search(line) and not active_debug:
            errors.append(f"{path}:{lineno}: debug CommandMenu is outside #if DEBUG")

        if not in_menu and any_command_menu.search(line):
            in_menu = True
            menu_start = lineno
            menu_in_debug = active_debug
            menu_brace_depth = line.count("{") - line.count("}")
            menu_lines = [(lineno, line)]
            if menu_brace_depth <= 0 and "{" in line:
                in_menu = False
        elif in_menu:
            menu_brace_depth += line.count("{") - line.count("}")
            menu_lines.append((lineno, line))
            if menu_brace_depth <= 0:
                if not menu_in_debug:
                    for mlno, mline in menu_lines:
                        if preview_markers.search(mline):
                            errors.append(
                                f"{path}:{menu_start}: CommandMenu contains debug/preview action ({path}:{mlno}) outside #if DEBUG"
                            )
                            break
                in_menu = False

if errors:
    print("check-brand: debug/preview menu guard failed:")
    for e in errors:
        print("  ", e)
    sys.exit(1)
PY
then
  fail=1
fi

if [[ "$fail" -ne 0 ]]; then
  exit 1
fi
echo "check-brand: ok"
