#!/usr/bin/env bash
# Runs azure-setup.sh with a fake az, which records every command and answers those that create or read accounts.
# With BLOBJAGER_TEST_AZURITE=1 the real az runs the container, policy and URL commands against Azurite on port 10000,
# and the URLs are tried out.
set -euo pipefail
cd "$(dirname "$0")/.."
tmp=$(mktemp -d); trap 'rm -rf "$tmp"' EXIT
REAL_AZ=$(command -v az || true); export REAL_AZ
export EP=http://127.0.0.1:10000/devstoreaccount1
cat > "$tmp/az" <<'FAKE'
#!/usr/bin/env bash
echo "$*" >> "$LOG"
real() { [ -n "${BLOBJAGER_TEST_AZURITE:-}" ]; }
emulator() { # the emulator speaks http
  local a args=(); for a in "$@"; do [ "$a" = --https-only ] || args+=("$a"); done
  "$REAL_AZ" "${args[@]}" --account-name devstoreaccount1 --blob-endpoint "$EP" || exit 1
}
case "$*" in
  "account show"*) echo Test ;;
  "storage account list"*) [ -n "${EXISTING:-}" ] && echo "$EXISTING" ;;
  "storage account show"*) echo "$EP/" ;;
  # The fixed key of the emulator, published by Microsoft: not a secret
  *"keys list"*) echo 'Eby8vdM02xNOcqFlqUwJPLlmEtlCDXJ1OUzFT50uSRZ6IFsuFq2UVErCz4I6tq/K1SZFPTOtr/KBHBeksoGMGw==' ;;
  *"management-policy show"*) echo "${OLD_DAYS:-}" ;;
  "storage container-rm create"*)
    if real; then AZURE_STORAGE_KEY=$(az x keys list) emulator storage container create --name "$5" --only-show-errors -o none; fi ;;
  "storage container policy list"*) if real; then emulator "$@"; else echo "${POLICIES:-}"; fi ;;
  "storage container policy"*) if real; then emulator "$@"; fi ;;
  *generate-sas*) if real; then emulator "$@"; else echo "se=2030-01-01&si=x&sig=abc"; fi ;;
esac
exit 0
FAKE
chmod +x "$tmp/az"; export PATH="$tmp:$PATH" LOG="$tmp/log" BLOBJAGER_TTY="$tmp/answers"
fail() { echo "azure-setup: $1" >&2; exit 1; }
# Every question reads the first line, so this is the answer to all; an empty line takes the default
run() { echo "$1" > "$tmp/answers"; : > "$LOG"; bash < azure-setup.sh; }
# Answers one question after the other
run_each() {
  : > "$LOG"; rm -f "$tmp/pipe"; mkfifo "$tmp/pipe"
  exec 9<> "$tmp/pipe"; printf '%s\n' "$@" >&9
  BLOBJAGER_TTY="$tmp/pipe" bash < azure-setup.sh; local code=$?
  exec 9>&-; return $code
}
url() { grep "^$EP/" <<< "$1" || fail 'no URL'; }

out=$(run_each 'Anna'"'"'s  PC_1!' '' '' ''); first=$(url "$out")
[[ $first == "$EP/pc-anna-s-pc-1?"* ]] || fail "wrong container: ${first%%\?*}"
grep -q -- '--allow-blob-public-access false' "$LOG" || fail 'public access is not switched off'
rule=$(grep 'management-policy create' "$LOG" | sed 's/.*--policy \(.*\) --only.*/\1/')
python3 - "$rule" <<'PY' || fail 'wrong clean-up rule'
import json, sys
d = json.loads(sys.argv[1])["rules"][0]["definition"]
assert d["actions"]["baseBlob"]["delete"]["daysAfterModificationGreaterThan"] == 121 and "prefixMatch" not in d["filters"]
PY
if grep -q 'Eby8' "$LOG"; then fail 'the account key is on a command line'; fi
grep -q 'generate-sas.*--https-only' "$LOG" || fail 'the URL allows http'

export EXISTING=blobjagerabc
out=$(run_each 'Bob' ''); other=$(url "$out")
if grep -qE 'account (create|update)|management-policy create' "$LOG"; then fail 'changed an existing account'; fi

export POLICIES=blobjager-20260101-00000000
out=$(run_each "Anna's  PC_1!" ''); second=$(url "$out")
grep -q 'container policy delete' "$LOG" || fail 'the old URL was not stopped'
out=$(run_each "Anna's  PC_1!" no)
if grep -qE 'policy (create|delete)|generate-sas' "$LOG"; then fail 'changed something after a no'; fi
unset POLICIES

OLD_DAYS=121 run_each 'Bob' '' > /dev/null
grep -q 'management-policy create.*"daysAfterModificationGreaterThan":121' "$LOG" || fail 'the clean-up rule of 1.0.0 was not widened'

if run '!!!' > /dev/null 2>&1; then fail 'accepted a name without letters'; fi
unset EXISTING
if run no > /dev/null 2>&1; then fail 'accepted "no" as a number of days'; fi
if grep -q ' create ' "$LOG"; then fail 'created something without a yes'; fi

if [ -n "${BLOBJAGER_TEST_AZURITE:-}" ]; then
  try() { local want=$1 what=$2 got; shift 2; got=$(curl -s -o /dev/null -w '%{http_code}' "$@"); [ "$got" = "$want" ] || fail "$what: got $got, expected $want"; }
  a=${second#*\?}; list='restype=container&comp=list'
  try 200 'list own backups' "$EP/pc-anna-s-pc-1?$list&$a"
  try 201 'write a backup' -X PUT -H 'x-ms-blob-type: BlockBlob' -d x "$EP/pc-anna-s-pc-1/x?$a"
  try 200 'read a backup' "$EP/pc-anna-s-pc-1/x?$a"
  try 403 'delete a backup' -X DELETE "$EP/pc-anna-s-pc-1/x?$a"
  try 403 'list the backups of another computer' "$EP/pc-bob?$list&$a"
  try 403 'use a replaced URL' "$EP/pc-anna-s-pc-1?$list&${first#*\?}"
  [ "$other" != "$second" ] || fail 'two computers have the same URL'
  echo 'azure-setup.sh: ok, with real URLs'
else
  echo 'azure-setup.sh: ok'
fi
