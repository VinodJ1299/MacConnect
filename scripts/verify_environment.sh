#!/usr/bin/env bash
# Non-destructive environment audit script for MacConnect (Phase 1+).
set -u

PASS=0
WARN=0
FAIL=0

ok()   { printf "[PASS] %s\n" "$1"; PASS=$((PASS + 1)); }
warn() { printf "[WARN] %s\n" "$1"; WARN=$((WARN + 1)); }
fail() { printf "[FAIL] %s\n" "$1"; FAIL=$((FAIL + 1)); }

echo "=== MacConnect Environment Verification ==="

# 1. Architecture & macOS
if [[ "$(uname -m)" == "arm64" ]]; then
  ok "Apple Silicon host ($(sw_vers -productVersion))"
else
  warn "Non-arm64 architecture: $(uname -m)"
fi

# 2. Swift
if command -v swift >/dev/null 2>&1; then
  ok "Swift available: $(swift --version 2>&1 | head -n 1)"
else
  fail "Swift compiler not found"
fi

# 3. Full Xcode
if xcodebuild -version >/dev/null 2>&1; then
  ok "Xcode available: $(xcodebuild -version | tr '\n' ' ')"
else
  fail "Full Xcode.app missing (xcodebuild unavailable; CLT only)"
fi

# 4. Java / JDK
if /usr/libexec/java_home >/dev/null 2>&1; then
  ok "JDK available: $(/usr/libexec/java_home)"
else
  fail "No Java JDK runtime installed (required for Android builds)"
fi

# 5. Android SDK
SDK_DIR="${ANDROID_HOME:-${ANDROID_SDK_ROOT:-$HOME/Library/Android/sdk}}"
if [[ -d "$SDK_DIR" ]]; then
  if [[ -n "${ANDROID_HOME:-}" || -n "${ANDROID_SDK_ROOT:-}" ]]; then
    ok "Android SDK found and exported at $SDK_DIR"
  else
    warn "Android SDK found at $SDK_DIR, but ANDROID_HOME/ANDROID_SDK_ROOT not set"
  fi
else
  fail "Android SDK directory not found"
fi

# 6. ADB & scrcpy
if command -v adb >/dev/null 2>&1; then
  ok "ADB available: $(adb --version 2>&1 | head -n 2 | tr '\n' ' ')"
else
  fail "adb not found in PATH"
fi

if command -v scrcpy >/dev/null 2>&1; then
  ok "scrcpy available: $(scrcpy --version 2>&1 | head -n 1)"
else
  fail "scrcpy not found in PATH"
fi

# 7. mDNS & Network
if command -v dns-sd >/dev/null 2>&1; then
  ok "Bonjour/mDNS CLI (dns-sd) available"
else
  fail "dns-sd not found"
fi

echo "=== Summary: PASS=$PASS WARN=$WARN FAIL=$FAIL ==="
if [[ "$FAIL" -gt 0 ]]; then
  exit 1
fi
exit 0
