#!/bin/zsh
# Buduje Ferry ze źródeł (Release, universal) i instaluje w /Applications.
# Użycie: ./scripts/install.sh
set -euo pipefail
cd "$(dirname "$0")/.."

if ! xcode-select -p >/dev/null 2>&1 || ! xcodebuild -version >/dev/null 2>&1; then
  echo "❌ Potrzebny jest Xcode (z App Store). Po instalacji uruchom: sudo xcode-select -s /Applications/Xcode.app"
  exit 1
fi

if ! command -v xcodegen >/dev/null 2>&1; then
  if command -v brew >/dev/null 2>&1; then
    echo "➜ Instaluję XcodeGen przez Homebrew…"
    brew install xcodegen
  else
    echo "❌ Brak XcodeGen i Homebrew. Zainstaluj Homebrew (https://brew.sh), a potem: brew install xcodegen"
    exit 1
  fi
fi

echo "➜ Generuję projekt…"
xcodegen generate --quiet

# Budujemy poza folderem projektu: foldery synchronizowane z iCloud (np. Biurko, Dokumenty)
# doklejają do plików atrybuty Findera, przez które codesign zgłasza błąd
# "resource fork, Finder information, or similar detritus not allowed".
BUILD_DIR="$(mktemp -d "${TMPDIR:-/tmp}/Ferry-build.XXXXXX")"
trap 'rm -rf "$BUILD_DIR"' EXIT

# Czyścimy rozszerzone atrybuty w źródłach (trafiają do paczki aplikacji).
xattr -cr Ferry 2>/dev/null || true

echo "➜ Buduję Ferry (Release)…"
xcodebuild -scheme Ferry -configuration Release -destination 'generic/platform=macOS' \
  SYMROOT="$BUILD_DIR" OBJROOT="$BUILD_DIR/obj" build -quiet

APP="$BUILD_DIR/Release/Ferry.app"
DEST="/Applications"
if [[ ! -w "$DEST" ]]; then
  DEST="$HOME/Applications"
  mkdir -p "$DEST"
fi

osascript -e 'quit app "Ferry"' >/dev/null 2>&1 || true
rm -rf "$DEST/Ferry.app"
ditto "$APP" "$DEST/Ferry.app"
echo "✅ Zainstalowano: $DEST/Ferry.app"
echo "   Ikona Ferry pojawi się w pasku menu."
open "$DEST/Ferry.app"
