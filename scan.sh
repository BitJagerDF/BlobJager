#!/usr/bin/env bash
# Scans the shell scripts and the GitHub workflows for mistakes and security problems.
# PowerShell is checked by PSScriptAnalyzer, in build.ps1.
set -euo pipefail
cd "$(dirname "$0")"
[ "$(uname -m)" = x86_64 ] || { echo 'scan.sh needs Linux on x86_64' >&2; exit 1; }

# name version sha256 url
get() {
  local dir=".tools/$1-$2"
  if [ ! -e "$dir/ok" ]; then
    mkdir -p "$dir"
    curl -fsSL --retry 5 --retry-delay 5 --retry-all-errors -o "$dir/download" "$4"
    echo "$3  $dir/download" | sha256sum -c --quiet -
    tar -xf "$dir/download" -C "$dir"
    rm "$dir/download"
    touch "$dir/ok"
  fi
  PATH="$PWD/$dir:$PWD/$dir/$1-v$2:$PATH"
}
shellcheck=0.12.0
actionlint=1.7.12
zizmor=1.33.1
get shellcheck $shellcheck 28827970d4166f58329182a0593f506ea54b40e34f18414ff43392baff9dc754 \
  "https://github.com/koalaman/shellcheck/releases/download/v$shellcheck/shellcheck-v$shellcheck.linux.x86_64.tar.xz"
get actionlint $actionlint 8aca8db96f1b94770f1b0d72b6dddcb1ebb8123cb3712530b08cc387b349a3d8 \
  "https://github.com/rhysd/actionlint/releases/download/v$actionlint/actionlint_${actionlint}_linux_amd64.tar.gz"
get zizmor $zizmor 3e6a301c7a820a2501915f5a9de8c0486da82bdec7965f068477538a98743d43 \
  "https://github.com/zizmorcore/zizmor/releases/download/v$zizmor/zizmor-x86_64-unknown-linux-gnu.tar.gz"

echo '== Shell scripts'
git ls-files -z '*.sh' | xargs -0 shellcheck
echo '== Workflows'
# actionlint does not know this runner yet
actionlint -ignore 'label "ubuntu-26.04" is unknown'
zizmor --no-progress .github
echo 'Scanned.'
