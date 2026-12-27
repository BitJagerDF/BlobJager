#!/usr/bin/env bash
# Prepares Azure for BlobJager and prints the URL to paste into its window.
# Meant for Azure Cloud Shell (https://shell.azure.com), where you are already signed in:
#   curl -fsSL https://raw.githubusercontent.com/BitJagerDF/BlobJager/main/azure-setup.sh | bash
# Run it again for a new URL when the old one expires. It then reuses what is there and changes nothing else.
set -euo pipefail

group=blobjager
container=backup
tty=${BLOBJAGER_TTY:-/dev/tty}   # the script itself may come through standard input

ask() { # question, default
  local answer
  read -r -p "$1 [$2]: " answer < "$tty" || true
  printf '%s' "${answer:-$2}"
}

main() {
  command -v az > /dev/null || { echo "Run this in Azure Cloud Shell: https://shell.azure.com" >&2; exit 1; }
  local subscription account region keep days policy endpoint expiry sas
  subscription=$(az account show --query name -o tsv)
  echo "BlobJager: preparing Azure in subscription '$subscription'."

  account=$(az storage account list --query "[?tags.app=='blobjager' && resourceGroup=='$group'].name | [0]" -o tsv)
  if [ -n "$account" ]; then
    echo "Found your storage account $account. Making a new URL for it."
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
    az storage container-rm create --name "$container" --storage-account "$account" --resource-group "$group" \
      --only-show-errors -o none
    # Daily backups need the full backup of their month, so keep a month longer
    days=$((keep + 31))
    policy='{"rules":[{"name":"remove-old-backups","enabled":true,"type":"Lifecycle","definition":{"filters":{"blobTypes":["blockBlob"],"prefixMatch":["'$container'/"]},"actions":{"baseBlob":{"delete":{"daysAfterModificationGreaterThan":'$days'}}}}}]}'
    az storage account management-policy create --account-name "$account" --resource-group "$group" \
      --policy "$policy" --only-show-errors -o none
    # Only now is it complete; without this mark a next run starts again
    az storage account update --name "$account" --resource-group "$group" --tags app=blobjager --only-show-errors -o none
  fi

  endpoint=$(az storage account show --name "$account" --resource-group "$group" --query primaryEndpoints.blob -o tsv)
  expiry=$(date -u -d '+1 year' +%Y-%m-%dT%H:%MZ)
  # In the environment, so the key is not visible in the list of processes
  AZURE_STORAGE_KEY=$(az storage account keys list --account-name "$account" --resource-group "$group" --query '[0].value' -o tsv)
  export AZURE_STORAGE_KEY
  # Read, create, write, list. No delete: the computer cannot remove its own backups
  sas=$(az storage container generate-sas --account-name "$account" --name "$container" \
    --permissions rcwl --expiry "$expiry" --https-only --only-show-errors -o tsv)
  [[ $sas == *sig=* ]] || { echo "Azure did not return a valid URL." >&2; exit 1; }

  cat <<END

Done. Copy this whole line and paste it into BlobJager:

$endpoint$container?$sas

Treat it like a password: with it, anybody can read these backups. It works until ${expiry%T*}.
BlobJager warns you two weeks before; then run this again for a new one.
END
}

main "$@"
