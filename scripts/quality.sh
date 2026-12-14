#!/bin/bash
# Wymaga XcodeGen i Pillow. Wyniki w nowym katalogu, opcjonalnie drugi argument z wzorcami.
set -euo pipefail
app=Ferry
out=${1:?Podaj nowy katalog wyników}
mkdir "$out"
out=$(cd "$out" && pwd)
baseline=${2:-}
if [[ -n $baseline ]]; then baseline=$(cd "$baseline" && pwd); fi
cd "$(dirname "$0")/.."
xcodegen generate --quiet
for language in pl en; do
    mkdir "$out/$language"
    region=PL
    if [[ $language == en ]]; then region=US; fi
    args=(-testLanguage "$language" -testRegion "$region" test)
    if [[ $language == en ]]; then args+=("-only-testing:${app}Tests/UISnapshotTests"); fi
    TEST_RUNNER_UI_SNAPSHOT_DIR="$out/$language" TEST_RUNNER_UI_SNAPSHOT_LANGUAGE="$language" \
      xcodebuild -scheme "$app" -jobs 4 -parallel-testing-enabled NO "${args[@]}" \
      > "$out/$language.log" 2>&1 || {
        grep -E 'error: |failed [(]|^Testing failed' "$out/$language.log" | tail -40 || true
        tail -20 "$out/$language.log"
        exit 1
    }
    grep 'Executed .* tests\|TEST SUCCEEDED' "$out/$language.log" | tail -3
done
python3 -I scripts/visual.py "$out" "$baseline"
