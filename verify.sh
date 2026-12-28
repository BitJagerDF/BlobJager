#!/usr/bin/env bash
# Runs build.ps1 on Linux with a pinned PowerShell in .tools, so nothing has to be installed.
set -euo pipefail
cd "$(dirname "$0")"

tests/azure-setup.test.sh

version=7.7.1
case "$(uname -m)" in
  x86_64)        arch=x64;   sha=a65a8c81e51dbc4d4f492c737b0a0c635444107748bfb470b04819932dde79eb ;;
  aarch64|arm64) arch=arm64; sha=e406d329edfec0a7c14b97acfce69c58365a4c709c8b682f1b4f71c0988d8ea1 ;;
  *) echo "Unsupported architecture: $(uname -m)" >&2; exit 1 ;;
esac

dir=".tools/pwsh-$version-$arch"
if [ ! -x "$dir/pwsh" ]; then
  mkdir -p "$dir"
  # GitHub sometimes refuses a download for a moment, with a 403
  curl -fsSL --retry 5 --retry-delay 5 --retry-all-errors -o "$dir.tar.gz" \
    "https://github.com/PowerShell/PowerShell/releases/download/v$version/powershell-$version-linux-$arch.tar.gz"
  echo "$sha  $dir.tar.gz" | sha256sum -c -
  tar -xzf "$dir.tar.gz" -C "$dir"
  rm "$dir.tar.gz"
  chmod +x "$dir/pwsh"
fi

# Invariant mode avoids a dependency on ICU; modules still ask for en-US, so allow cultures it does not know.
export POWERSHELL_TELEMETRY_OPTOUT=1 DOTNET_SYSTEM_GLOBALIZATION_INVARIANT=1
export DOTNET_SYSTEM_GLOBALIZATION_PREDEFINED_CULTURES_ONLY=false
exec "$dir/pwsh" -NoProfile -NonInteractive -File build.ps1
