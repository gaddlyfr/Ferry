#!/bin/bash
# Podpisuje kopię uniwersalnej aplikacji Release. Nie zmienia oryginału.
# Użycie: bash scripts/notarize.sh /ścieżka/App.app nowy-katalog
set -euo pipefail
app=Ferry
: "${DEVELOPER_ID:?Wskaż pełną nazwę Developer ID Application}"
: "${NOTARY_PROFILE:?Wskaż profil notarytool z Pęku kluczy}"
[[ "$DEVELOPER_ID" == "Developer ID Application: "* ]] || exit 2
security find-identity -v -p codesigning | grep -F "\"${DEVELOPER_ID}\"" >/dev/null || {
    echo 'Brak certyfikatu Developer ID Application z kluczem prywatnym.' >&2
    exit 1
}
src=${1:?Podaj aplikację Release}
dest=${2:?Podaj nowy katalog wyjściowy}
plist="$src/Contents/Info.plist"
[[ $(/usr/libexec/PlistBuddy -c 'Print CFBundleIdentifier' "$plist") == 'com.local.ferry' ]]
version=$(/usr/libexec/PlistBuddy -c 'Print CFBundleShortVersionString' "$plist")
[[ $version =~ ^[0-9]+(\.[0-9]+)+$ ]]
lipo "$src/Contents/MacOS/$app" -verify_arch arm64
lipo "$src/Contents/MacOS/$app" -verify_arch x86_64
mkdir "$dest"
work=$(mktemp -d)
trap 'rm -rf -- "$work"' EXIT
copy="$work/$app.app"
ditto "$src" "$copy"
sign=(--force --options runtime --timestamp --sign "$DEVELOPER_ID")
if [[ $app == Lumen ]]; then
    codesign "${sign[@]}" "$copy/Contents/Resources/Lumen.saver"
    sign+=(--entitlements "$(dirname "$0")/Lumen.entitlements")
fi
codesign "${sign[@]}" "$copy"
codesign --verify --deep --strict "$copy"
ditto -c -k --norsrc --keepParent "$copy" "$work/upload.zip"
xcrun notarytool submit "$work/upload.zip" --keychain-profile "$NOTARY_PROFILE" --wait
xcrun stapler staple "$copy"
xcrun stapler validate "$copy"
spctl --assess --type execute "$copy"
ditto -c -k --norsrc --keepParent "$copy" "$dest/$app-$version.zip"
shasum -a 256 "$dest/$app-$version.zip"
