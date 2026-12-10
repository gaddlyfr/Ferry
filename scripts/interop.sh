#!/bin/zsh
# Test zgodności Mac ↔ Windows: buduje ferry-cli (Ferry.Core w C#) i uruchamia InteropTests przez localhost.
# Wymaga .NET 9 SDK (np. w ~/.dotnet). Użycie: ./scripts/interop.sh
set -o pipefail
cd "$(dirname "$0")/.."
DOTNET="${DOTNET:-$(command -v dotnet || echo "$HOME/.dotnet/dotnet")}"
export DOTNET_CLI_TELEMETRY_OPTOUT=1 DOTNET_NOLOGO=1
"$DOTNET" build windows/Ferry.Cli -c Release -v q -o build/ferry-cli 2>&1 | grep -E "error|warning" ; true
xcodegen generate --quiet || exit 1
TEST_RUNNER_FERRY_CLI="$PWD/build/ferry-cli/ferry-cli.dll" TEST_RUNNER_DOTNET="$DOTNET" \
  xcodebuild -scheme Ferry test -only-testing:FerryTests/InteropTests 2>&1 \
  | grep -E "error:|Test Case.*(passed|failed|skipped)|Executed [0-9]+ tests?, .*seconds$|TEST (SUCCEEDED|FAILED)" | sort -u
