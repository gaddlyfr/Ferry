#!/bin/zsh
# Buduje wersję dla Windows (także na Macu — tylko kompilacja WPF) i uruchamia testy Ferry.Core.
# Wymaga .NET 9 SDK. Użycie: ./scripts/check-windows.sh
set -o pipefail
cd "$(dirname "$0")/../windows"
DOTNET="${DOTNET:-$(command -v dotnet || echo "$HOME/.dotnet/dotnet")}"
export DOTNET_CLI_TELEMETRY_OPTOUT=1 DOTNET_NOLOGO=1
"$DOTNET" build Ferry/Ferry.csproj -v q 2>&1 | grep -E "error|warning|Build succeeded|Kompilacja" | sort -u
"$DOTNET" test Ferry.Core.Tests -v q 2>&1 | grep -E "error|Passed!|Failed!|Powodzenie|Niepowodzenie" | sort -u
