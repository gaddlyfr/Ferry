#!/bin/zsh
# Test zgodności Mac ↔ Windows: buduje most-cli (Most.Core w C#) i uruchamia InteropTests przez localhost.
# Wymaga .NET 9 SDK (np. w ~/.dotnet). Użycie: ./scripts/interop.sh
set -o pipefail
cd "$(dirname "$0")/.."
DOTNET="${DOTNET:-$(command -v dotnet || echo "$HOME/.dotnet/dotnet")}"
export DOTNET_CLI_TELEMETRY_OPTOUT=1 DOTNET_NOLOGO=1
"$DOTNET" build windows/Most.Cli -c Release -v q -o build/most-cli 2>&1 | grep -E "error|warning" ; true
xcodegen generate --quiet || exit 1
TEST_RUNNER_MOST_CLI="$PWD/build/most-cli/most-cli.dll" TEST_RUNNER_DOTNET="$DOTNET" \
  xcodebuild -scheme Most test -only-testing:MostTests/InteropTests 2>&1 \
  | grep -E "error:|Test Case.*(passed|failed|skipped)|Executed [0-9]+ tests?, .*seconds$|TEST (SUCCEEDED|FAILED)" | sort -u
