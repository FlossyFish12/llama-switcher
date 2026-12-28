#!/bin/bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT_DIR"

INSTALL=false
for arg in "$@"; do
  case "$arg" in
    --install) INSTALL=true ;;
    *)
      echo "Unknown argument: $arg" >&2
      exit 2
      ;;
  esac
done

echo "==> Running automated test suite"
swift run LlamaSwitcherTestRunner

echo "==> Building release binary (Swift 6, warnings-as-errors)"
swift build -c release -Xswiftc -warnings-as-errors
BIN_DIR="$(swift build -c release --show-bin-path)"
BIN_PATH="$BIN_DIR/LlamaSwitcher"
if [[ ! -x "$BIN_PATH" ]]; then
  echo "Release binary not found at $BIN_PATH" >&2
  exit 1
fi

BUNDLE="$ROOT_DIR/dist/LlamaSwitcher.app"
rm -rf "$BUNDLE"
mkdir -p "$BUNDLE/Contents/MacOS" "$BUNDLE/Contents/Resources"

cat > "$BUNDLE/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
	<key>CFBundleExecutable</key>
	<string>llama-switcher</string>
	<key>CFBundleIdentifier</key>
	<string>ai.abdelaziz.llama-switcher</string>
	<key>CFBundleName</key>
	<string>LlamaSwitcher</string>
	<key>CFBundlePackageType</key>
	<string>APPL</string>
	<key>CFBundleShortVersionString</key>
	<string>2.1.0</string>
	<key>CFBundleVersion</key>
	<string>2.1.0</string>
	<key>LSMinimumSystemVersion</key>
	<string>14.0</string>
	<key>LSUIElement</key>
	<true/>
	<key>NSHighResolutionCapable</key>
	<true/>
</dict>
</plist>
PLIST

plutil -lint "$BUNDLE/Contents/Info.plist"
install -m 755 "$BIN_PATH" "$BUNDLE/Contents/MacOS/llama-switcher"

echo "==> Signing bundle"
codesign --force --sign - "$BUNDLE"
codesign --verify --strict --verbose=2 "$BUNDLE"

echo "Built and signed: $BUNDLE"

if [[ "$INSTALL" != "true" ]]; then
  exit 0
fi

TARGET="/Applications/LlamaSwitcher.app"
BACKUP="$ROOT_DIR/dist/LlamaSwitcher-v1.1-backup.app"
PLIST="$HOME/Library/LaunchAgents/ai.abdelaziz.llama-switcher.plist"
DOMAIN="gui/$(id -u)"
SERVICE="$DOMAIN/ai.abdelaziz.llama-switcher"

if [[ -d "$TARGET" && ! -d "$BACKUP" ]]; then
  echo "==> Backing up existing app to $BACKUP"
  cp -a "$TARGET" "$BACKUP"
fi

echo "==> Stopping LaunchAgent before replacing signed bundle (clears macOS LWCR cdhash)"
launchctl bootout "$SERVICE" 2>/dev/null || true
for _ in {1..20}; do
  if ! pgrep -f '/Applications/LlamaSwitcher.app/Contents/MacOS/llama-switcher' >/dev/null 2>&1; then
    break
  fi
  sleep 0.1
done

STAGING="/Applications/.LlamaSwitcher.app.staging.$$"
rm -rf "$STAGING"
cp -a "$BUNDLE" "$STAGING"
rm -rf "$TARGET"
mv "$STAGING" "$TARGET"
codesign --verify --strict --verbose=2 "$TARGET"

ERR_LOG="$HOME/.local/state/llama-swap/switcher.err"
BEFORE_ERR_BYTES=0
if [[ -f "$ERR_LOG" ]]; then
  BEFORE_ERR_BYTES="$(wc -c < "$ERR_LOG" | tr -d ' ')"
fi

echo "==> Bootstrapping LaunchAgent ai.abdelaziz.llama-switcher"
launchctl bootstrap "$DOMAIN" "$PLIST"
launchctl kickstart "$SERVICE" 2>/dev/null || true

RUNNING_PID=""
for _ in {1..30}; do
  RUNNING_PID="$(pgrep -f '/Applications/LlamaSwitcher.app/Contents/MacOS/llama-switcher' | head -n 1 || true)"
  if [[ -n "$RUNNING_PID" ]]; then
    break
  fi
  sleep 0.2
done

if [[ -z "$RUNNING_PID" ]]; then
  echo "LlamaSwitcher did not stay running after bootstrap" >&2
  [[ -f "$ERR_LOG" ]] && tail -n 30 "$ERR_LOG" >&2
  exit 1
fi

sleep 1.0
if ! kill -0 "$RUNNING_PID" 2>/dev/null; then
  echo "LlamaSwitcher exited unexpectedly (pid $RUNNING_PID)" >&2
  [[ -f "$ERR_LOG" ]] && tail -n 30 "$ERR_LOG" >&2
  exit 1
fi

AFTER_ERR_BYTES=0
if [[ -f "$ERR_LOG" ]]; then
  AFTER_ERR_BYTES="$(wc -c < "$ERR_LOG" | tr -d ' ')"
fi
if [[ "$AFTER_ERR_BYTES" -gt "$BEFORE_ERR_BYTES" ]]; then
  echo "New stderr output detected in $ERR_LOG:" >&2
  tail -c +"$((BEFORE_ERR_BYTES + 1))" "$ERR_LOG" >&2
  exit 1
fi

echo "==> Checking live llama-swap status (read-only)"
RUNNING_JSON="$(curl -fsS --max-time 3 http://127.0.0.1:8080/running)"
echo "llama-swap /running: $RUNNING_JSON"
echo "PASS installed LlamaSwitcher v2.1.0 (pid $RUNNING_PID)"
