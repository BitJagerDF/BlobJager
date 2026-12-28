#!/usr/bin/env bash
# Prepares Azure for BlobJager and prints the URL to paste into its window.
# Meant for Azure Cloud Shell (https://shell.azure.com), where you are already signed in:
#   curl -fsSL https://raw.githubusercontent.com/BitJagerDF/BlobJager/main/azure-setup.sh | bash
# Run it once for every computer: each gets its own container, and a URL that opens only that container.
# Run it again with the same name for a new URL. The old one then stops working: use that when a URL expires, when it
# leaked, or when a computer was stolen.
set -euo pipefail

group=blobjager
tty=${BLOBJAGER_TTY:-/dev/tty}   # the script itself may come through standard input

ask() { # question, default
  local answer
  read -r -p "$1 [$2]: " answer < "$tty" || true
  printf '%s' "${answer:-$2}"
}

# "PC of Anna" -> pc-pc-of-anna. Azure allows 3-63 lower-case letters, digits and single hyphens
container_name() {
  local n
  n=$(printf '%s' "$1" | LC_ALL=C tr '[:upper:]' '[:lower:]' | LC_ALL=C sed -E 's/[^a-z0-9]+/-/g; s/^-+//; s/-+$//' | cut -c1-55 | sed -E 's/-+$//')
  [ -z "$n" ] || printf 'pc-%s' "$n"
}

# Removes old backups in every container of this account. Daily backups need the full backup of their month,
# so they are kept a month longer.
set_cleanup() { # account, days
  local policy
  policy='{"rules":[{"name":"remove-old-backups","enabled":true,"type":"Lifecycle","definition":{"filters":{"blobTypes":["blockBlob"]},"actions":{"baseBlob":{"delete":{"daysAfterModificationGreaterThan":'$2'}}}}}]}'
  az storage account management-policy create --account-name "$1" --resource-group "$group" \
    --policy "$policy" --only-show-errors -o none
}

# Version 1.0.0 cleaned up only the container "backup". Changes that rule only when it is the only one.
widen_cleanup() { # account
  local days
  days=$(az storage account management-policy show --account-name "$1" --resource-group "$group" --only-show-errors -o tsv \
    --query "(length(policy.rules)==\`1\` && policy.rules[?name=='remove-old-backups' && definition.filters.prefixMatch==['backup/']].definition.actions.baseBlob.delete.daysAfterModificationGreaterThan | [0]) || ''" 2> /dev/null) || days=
  days=${days%.*}
  if [[ $days =~ ^[0-9]+$ ]]; then
    echo "Old backups will now be removed from every container after $days days, not only from 'backup'."
    set_cleanup "$1" "$days"
  fi
}

main() {
  command -v az > /dev/null || { echo "Run this in Azure Cloud Shell: https://shell.azure.com" >&2; exit 1; }
  local subscription account region keep computer container policies policy old endpoint expiry sas
  subscription=$(az account show --query name -o tsv)
  echo "BlobJager: preparing Azure in subscription '$subscription'."

  computer=$(ask "Name of the computer you want to back up (see the title of the BlobJager window)" "")
  container=$(container_name "$computer")
  [ -n "$container" ] || { echo "Give a name with letters or digits, such as anna-laptop." >&2; exit 1; }

  account=$(az storage account list --query "[?tags.app=='blobjager' && resourceGroup=='$group'].name | [0]" -o tsv)
  if [ -n "$account" ]; then
    echo "Found your storage account $account."
    widen_cleanup "$account"
  else
    echo "This creates a storage account. Azure charges for what you store."
    region=$(ask "Azure region" westeurope)
    keep=$(ask "How many days back do you want to be able to restore?" 90)
    [[ $keep =~ ^[1-9][0-9]{0,3}$ ]] || { echo "Give a whole number of days." >&2; exit 1; }
    [ "$(ask "Create it now? (yes/no)" yes)" = yes ] || { echo "Nothing was created."; exit 0; }

    account=blobjager$(od -An -N6 -tx1 /dev/urandom | tr -d ' \n')
    echo "Creating storage account $account. This takes about a minute..."
    az provider register --namespace Microsoft.Storage --wait --only-show-errors
    az group create --name "$group" --location "$region" --only-show-errors -o none
    az storage account create --name "$account" --resource-group "$group" --location "$region" \
      --sku Standard_LRS --kind StorageV2 --https-only true --min-tls-version TLS1_2 \
      --allow-blob-public-access false --only-show-errors -o none
    # Undo for overwritten or deleted files
    az storage account blob-service-properties update --account-name "$account" --resource-group "$group" \
      --enable-delete-retention true --delete-retention-days 30 --only-show-errors -o none
    set_cleanup "$account" $((keep + 31))
    # Only now is it complete; without this mark a next run starts again
    az storage account update --name "$account" --resource-group "$group" --tags app=blobjager --only-show-errors -o none
  fi

  az storage container-rm create --name "$container" --storage-account "$account" --resource-group "$group" \
    --only-show-errors -o none

  # In the environment, so the key is not visible in the list of processes
  AZURE_STORAGE_KEY=$(az storage account keys list --account-name "$account" --resource-group "$group" --query '[0].value' -o tsv)
  export AZURE_STORAGE_KEY

  # What the URL may do is kept in a policy on the container. Without its policy a URL is worthless: that revokes it.
  policies=$(az storage container policy list --account-name "$account" --container-name "$container" \
    --query 'keys(@)' --only-show-errors -o tsv)
  if grep -q '^blobjager-' <<< "$policies"; then
    echo "$computer already has a URL. A new one replaces it: the old one stops working."
    [ "$(ask "Make a new URL? (yes/no)" yes)" = yes ] || { echo "Nothing was changed."; exit 0; }
  fi
  for old in $policies; do
    [[ $old == blobjager-* ]] || continue
    az storage container policy delete --account-name "$account" --container-name "$container" --name "$old" \
      --only-show-errors -o none
  done
  policy=blobjager-$(date -u +%Y%m%d)-$(od -An -N4 -tx1 /dev/urandom | tr -d ' \n')
  # Read, create, write, list. No delete: the computer cannot remove its own backups
  az storage container policy create --account-name "$account" --container-name "$container" --name "$policy" \
    --permissions rcwl --only-show-errors -o none

  endpoint=$(az storage account show --name "$account" --resource-group "$group" --query primaryEndpoints.blob -o tsv)
  # The date is in the URL itself, so BlobJager can warn in time
  expiry=$(date -u -d '+1 year' +%Y-%m-%dT%H:%MZ)
  sas=$(az storage container generate-sas --account-name "$account" --name "$container" \
    --policy-name "$policy" --expiry "$expiry" --https-only --only-show-errors -o tsv)
  [[ $sas == *sig=* ]] || { echo "Azure did not return a valid URL." >&2; exit 1; }

  cat <<END

Done. Copy this whole line and paste it into BlobJager on $computer:

$endpoint$container?$sas

Only for $computer: run this again for another computer. It can take half a minute before the URL works.
Treat it like a password: with it, anybody can read the backups of this computer. It works until ${expiry%T*}, and
BlobJager warns you two weeks before. Leaked, or computer stolen? Run this again with the same name: this URL then stops.
END
}

main "$@"
