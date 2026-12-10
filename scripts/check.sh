#!/bin/zsh
# Generuje projekt, buduje i uruchamia testy. Wypisuje tylko błędy i podsumowanie.
set -o pipefail
cd "$(dirname "$0")/.."
xcodegen generate --quiet || exit 1
xcodebuild -scheme Ferry -configuration Debug build 2>&1 | grep -E "\.(swift|metal):[0-9]+:[0-9]+: (error|warning):|BUILD (SUCCEEDED|FAILED)" | sort -u
xcodebuild -scheme Ferry test 2>&1 | grep -E "\.swift:[0-9]+: error:|\.swift:[0-9]+:[0-9]+: error:|Executed [0-9]+ tests?, .*seconds$|TEST (SUCCEEDED|FAILED)" | sort -u | tail -25
