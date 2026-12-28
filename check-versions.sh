#!/usr/bin/env bash
# Fails when a tool that is pinned in a script has a newer release. Dependabot watches the rest: the actions and
# tests/emulator. Needs gh, signed in or with GH_TOKEN.
set -euo pipefail
cd "$(dirname "$0")"
old=0

# name repository pinned-version file
check() {
  local latest
  latest=$(gh api "repos/$2/releases/latest" --jq .tag_name)
  latest=${latest#v}
  [ -n "$3" ] || { echo "$1: no version found in $4" >&2; exit 2; }
  if [ "$3" = "$latest" ]; then echo "$1 $3 is the latest"; return; fi
  echo "$1 $3 -> $latest: update the version and its checksum in $4"
  old=1
}
module() { sed -n "s/.*Name = '$1'; Version = '\([^']*\)'.*/\1/p" build.ps1; }

check PowerShell PowerShell/PowerShell "$(sed -n 's/^version=//p' verify.sh)" verify.sh
check Pester pester/Pester "$(module Pester)" build.ps1
check PSScriptAnalyzer PowerShell/PSScriptAnalyzer "$(module PSScriptAnalyzer)" build.ps1
check shellcheck koalaman/shellcheck "$(sed -n 's/^shellcheck=//p' scan.sh)" scan.sh
check actionlint rhysd/actionlint "$(sed -n 's/^actionlint=//p' scan.sh)" scan.sh
check zizmor zizmorcore/zizmor "$(sed -n 's/^zizmor=//p' scan.sh)" scan.sh
exit $old
