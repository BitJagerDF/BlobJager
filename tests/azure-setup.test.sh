#!/usr/bin/env bash
# Runs azure-setup.sh with a fake az: checks its order, answers and output, not Azure itself.
set -euo pipefail
cd "$(dirname "$0")/.."
tmp=$(mktemp -d); trap 'rm -rf "$tmp"' EXIT
cat > "$tmp/az" <<'FAKE'
#!/usr/bin/env bash
echo "$*" >> "$LOG"
case "$*" in
  "account show"*) echo Test ;;
  "storage account list"*) [ -n "${EXISTING:-}" ] && echo "$EXISTING" ;;
  "storage account show"*) echo "https://acc.blob.core.windows.net/" ;;
  *"keys list"*) echo SECRETKEY ;;
  *generate-sas*) echo "sp=rcwl&sig=abc" ;;
esac
exit 0
FAKE
chmod +x "$tmp/az"; export PATH="$tmp:$PATH" LOG="$tmp/log" BLOBJAGER_TTY="$tmp/answers"
fail() { echo "azure-setup: $1" >&2; exit 1; }
url='https://acc.blob.core.windows.net/backup?sp=rcwl&sig=abc'

echo > "$tmp/answers"
: > "$LOG"
out=$(bash < azure-setup.sh)
grep -qxF "$url" <<< "$out" || fail 'no URL after creating'
grep -q -- '--allow-blob-public-access false' "$LOG" || fail 'public access is not switched off'
policy=$(grep 'management-policy create' "$LOG" | sed 's/.*--policy \(.*\) --only.*/\1/')
[ "$(python3 -c 'import json,sys; print(json.loads(sys.argv[1])["rules"][0]["definition"]["actions"]["baseBlob"]["delete"]["daysAfterModificationGreaterThan"])' "$policy")" = 121 ] || fail 'wrong lifecycle rule'
! grep -q SECRETKEY "$LOG" || fail 'the account key is on a command line'

: > "$LOG"
out=$(EXISTING=blobjagerabc bash < azure-setup.sh)
grep -qxF "$url" <<< "$out" || fail 'no URL for an existing account'
! grep -qE ' (create|update) ' "$LOG" || fail 'changed an existing account'

echo no > "$tmp/answers"; : > "$LOG"
bash < azure-setup.sh > /dev/null 2>&1 && fail 'accepted "no" as a number of days'
! grep -q ' create ' "$LOG" || fail 'created something without a yes'
echo 'azure-setup.sh: ok'
