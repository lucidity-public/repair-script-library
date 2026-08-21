#!/bin/bash
SOURCE_VM=$1
SOURCE_RG=$2
REPAIR_VM=$3
REPAIR_RG=$4

echo "============================================"
echo "Fetching data disks from $SOURCE_VM..."
echo "============================================"

DISKS=$(az vm show -g $SOURCE_RG -n $SOURCE_VM \
  --query "storageProfile.dataDisks[].{id:managedDisk.id, name:name, lun:lun}" \
  -o json)

DISK_COUNT=$(echo $DISKS | jq length)
echo "Found $DISK_COUNT data disk(s):"
echo $DISKS | jq -r '.[] | "  - \(.name) (LUN \(.lun))"'

# Get existing data disks on repair VM
EXISTING=$(az vm show -g $REPAIR_RG -n $REPAIR_VM \
  --query "storageProfile.dataDisks[].{lun:lun, id:managedDisk.id}" \
  -o json)

NEW_DISK_IDS=()
LUN_OFFSET=2

echo ""
echo "============================================"
echo "Creating snapshots of data disks..."
echo "============================================"

SNAPSHOT_DISKS="[]"
INDEX=0

while IFS= read -r disk; do
  DISK_ID=$(echo $disk | jq -r '.id')
  DISK_NAME=$(echo $disk | jq -r '.name')
  ORIGINAL_LUN=$(echo $disk | jq -r '.lun')
  NEW_LUN=$((ORIGINAL_LUN + LUN_OFFSET))
  SNAPSHOT_NAME="${DISK_NAME}-repro-snap-$(date +%Y%m%d%H%M%S)"
  COPY_NAME="${DISK_NAME}-repro-copy-$(date +%Y%m%d%H%M%S)"

  echo "Creating snapshot of $DISK_NAME..."
  az snapshot create -g $SOURCE_RG -n $SNAPSHOT_NAME \
    --source $DISK_ID --query "id" -o tsv

  echo "Creating disk from snapshot..."
  COPY_ID=$(az disk create -g $SOURCE_RG -n $COPY_NAME \
    --source $SNAPSHOT_NAME \
    --sku StandardSSD_LRS \
    --zone 1 \
    --query "id" -o tsv)

  echo "  ✅ Copy disk created: $COPY_NAME (LUN $NEW_LUN)"

  SNAPSHOT_DISKS=$(echo $SNAPSHOT_DISKS | jq \
    --arg id "$COPY_ID" \
    --argjson lun $NEW_LUN \
    '. + [{lun: $lun, createOption: "Attach", managedDisk: {id: $id}}]')

  # Delete snapshot after disk created
  az snapshot delete -g $SOURCE_RG -n $SNAPSHOT_NAME --yes --no-wait

done < <(echo $DISKS | jq -c '.[]')

echo ""
echo "============================================"
echo "Attaching copy disks to repair VM..."
echo "============================================"

EXISTING_JSON=$(echo $EXISTING | jq -c \
  '[.[] | {lun: .lun, createOption: "Attach", managedDisk: {id: .id}}]')

COMBINED=$(echo "[$EXISTING_JSON, $SNAPSHOT_DISKS]" | jq -c '[.[][]]')

az rest --method patch \
  --url "https://management.azure.com/subscriptions/6637c070-bb5b-47fe-a5fa-11429fe4b9fd/resourceGroups/$REPAIR_RG/providers/Microsoft.Compute/virtualMachines/$REPAIR_VM?api-version=2023-03-01" \
  --headers "Content-Type=application/json" \
  --body "{\"properties\": {\"storageProfile\": {\"dataDisks\": $COMBINED}}}"

echo ""
echo "============================================"
echo "Verifying final disk layout on repair VM..."
echo "============================================"
az vm show -g $REPAIR_RG -n $REPAIR_VM \
  --query "storageProfile.dataDisks[].{name:name, lun:lun}" \
  -o table

echo ""
echo "✅ Done. All Lucidity data disk copies attached to repair VM."
