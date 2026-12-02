#!/usr/bin/env bash
# launch.sh - retry-launch an Always Free A1 instance from GitHub Actions.
#
# Each run:
#   1. Bail out (and disable the schedule) if an A1 instance already exists.
#   2. Try every availability domain at each size in SIZES, biggest first.
#   3. On the first success: notify via ntfy and disable the schedule so it
#      can never launch a second instance.
#
# Env set by launch.yml: OCI_TENANCY, COMPARTMENT_OCID, SUBNET_OCID,
#   SSH_PUBLIC_KEY, NTFY_TOPIC, GH_TOKEN
# Optional env: NTFY_EMAIL, BOOT_GB, SIZES ("ocpus:memGB ..."), DISPLAY_NAME
set -u

BOOT_GB="${BOOT_GB:-200}"
SIZES="${SIZES:-2:12 1:6}"
DISPLAY_NAME="${DISPLAY_NAME:-ServerV3}"

echo "$SSH_PUBLIC_KEY" > /tmp/key.pub

notify() {
  local args=()
  if [ -n "${NTFY_EMAIL:-}" ]; then
    args+=(-H "Email: $NTFY_EMAIL")
  fi
  curl -s "${args[@]}" -d "$1" "https://ntfy.sh/$NTFY_TOPIC" > /dev/null
}

# --- Guard: never launch a second A1 if one exists or is being created -------
list_out=$(oci compute instance list --compartment-id "$COMPARTMENT_OCID" --all 2>/tmp/list.err)
list_rc=$?
if [ $list_rc -ne 0 ]; then
  echo "Could not list existing instances:"
  cat /tmp/list.err
  exit 2
fi
count=$(echo "$list_out" | jq -r '[.data[]? | select(.shape == "VM.Standard.A1.Flex") | select(."lifecycle-state" != "TERMINATED" and ."lifecycle-state" != "TERMINATING")] | length' 2>/dev/null)
count="${count:-0}"
if [ "$count" -gt 0 ]; then
  echo "An A1 instance already exists ($count). Disabling the schedule."
  gh workflow disable launch.yml
  exit 0
fi

# --- Image lookup ------------------------------------------------------------
IMAGE_OCID=$(oci compute image list --compartment-id "$OCI_TENANCY" \
  --operating-system "Canonical Ubuntu" --operating-system-version "24.04" \
  --shape VM.Standard.A1.Flex --sort-by TIMECREATED --sort-order DESC \
  --limit 1 --query 'data[0].id' --raw-output)

if [ -z "$IMAGE_OCID" ]; then echo "Image lookup returned nothing"; exit 2; fi

SOURCE="{\"sourceType\":\"image\",\"imageId\":\"$IMAGE_OCID\",\"bootVolumeSizeInGBs\":$BOOT_GB,\"bootVolumeVpusPerGB\":10}"

AGENT='{"isMonitoringDisabled":false,"isManagementDisabled":true,"areAllPluginsDisabled":false,"pluginsConfig":[
{"name":"Vulnerability Scanning","desiredState":"DISABLED"},
{"name":"Compute Instance Monitoring","desiredState":"ENABLED"},
{"name":"Custom Logs Monitoring","desiredState":"ENABLED"},
{"name":"Compute Instance Run Command","desiredState":"ENABLED"},
{"name":"Cloud Guard Workload Protection","desiredState":"ENABLED"},
{"name":"Bastion","desiredState":"DISABLED"},
{"name":"Block Volume Management","desiredState":"DISABLED"},
{"name":"Management Agent","desiredState":"DISABLED"}]}'

launch() {  # $1 = availability domain, $2 = OCPUs, $3 = memory in GB
  oci compute instance launch \
    --availability-domain "$1" \
    --compartment-id "$COMPARTMENT_OCID" \
    --display-name "$DISPLAY_NAME" \
    --shape VM.Standard.A1.Flex \
    --shape-config "{\"ocpus\":$2,\"memoryInGBs\":$3}" \
    --source-details "$SOURCE" \
    --subnet-id "$SUBNET_OCID" \
    --vnic-display-name SV3_VNIC \
    --assign-public-ip true \
    --is-pv-encryption-in-transit-enabled true \
    --instance-options '{"areLegacyImdsEndpointsDisabled":true}' \
    --agent-config "$AGENT" \
    --ssh-authorized-keys-file /tmp/key.pub 2>&1
}

ADS=$(oci iam availability-domain list --compartment-id "$OCI_TENANCY" \
        --query 'data[].name' | jq -r '.[]')
if [ -z "$ADS" ]; then echo "No availability domains returned"; exit 2; fi

rc_final=0
for AD in $ADS; do
  for size in $SIZES; do
    ocpus="${size%%:*}"
    mem="${size##*:}"
    out=$(launch "$AD" "$ocpus" "$mem"); rc=$?

    if [ $rc -eq 0 ]; then
      notify "Oracle VM $DISPLAY_NAME created in $AD (${ocpus} OCPU / ${mem} GB)"
      gh workflow disable launch.yml
      exit 0
    fi
    if echo "$out" | grep -qiE "out of (host )?capacity"; then
      echo "No capacity in $AD for ${ocpus} OCPU / ${mem} GB"
      continue
    fi
    if echo "$out" | grep -qiE 'TooManyRequests|"status": ?429'; then
      echo "Rate limited; backing off 60s"
      sleep 60
      continue
    fi
    echo "Unexpected error in $AD (${ocpus} OCPU / ${mem} GB):"
    echo "$out"
    rc_final=2
  done
done
exit $rc_final
