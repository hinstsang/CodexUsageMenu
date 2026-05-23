#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
APP="$ROOT/.build/Codex Usage Menu.app"
BINARY="$ROOT/.build/release/CodexUsageMenu"

swift build -c release --package-path "$ROOT"

mkdir -p "$APP/Contents/MacOS"
mkdir -p "$APP/Contents/Resources"

cp "$ROOT/Resources/Info.plist" "$APP/Contents/Info.plist"
cp "$BINARY" "$APP/Contents/MacOS/CodexUsageMenu"
chmod +x "$APP/Contents/MacOS/CodexUsageMenu"

echo "$APP"
