#!/bin/bash

# SPDX-FileCopyrightText: 2020-2026 Tigerblue77 and the Dell iDRAC fan controller Docker image contributors
# SPDX-License-Identifier: AGPL-3.0-only

# map-server.sh : read-only inventory of a server, for writing a fan profile.
#
# It lists what the server is, its fans and temperature sensors, every drive with the bay it sits in,
# and every PCIe card (NVMe, GPU, HBA, NIC) with the slot it sits in. It changes nothing: it only reads
# /sys, runs dmidecode and lspci, and asks the iDRAC for its sensor list.
#
# Run it on the host (Unraid, Proxmox, any Linux), as root, not in the container : the container can't
# read PCIe slots (no dmidecode) and sees only what Docker shows it.
#   bash map-server.sh > map.txt
#
# The iDRAC part runs ipmitool inside the fan controller container, which already has the login. Set
# FAN_CONTAINER if yours isn't called dell_idrac_fan_controller:  FAN_CONTAINER=fans bash map-server.sh
#
# Serial numbers are shortened to their last 4 characters, so the output is safe to paste anywhere.

FAN_CONTAINER="${FAN_CONTAINER:-dell_idrac_fan_controller}"

section() { printf '\n== %s ==\n' "$1"; }
read_file() { [ -r "$1" ] && tr -d '\n' < "$1" | sed 's/^ *//; s/ *$//'; }
short_serial() { local S="$1"; [ ${#S} -gt 4 ] && echo "...${S: -4}" || echo "$S"; }

# Runs ipmitool through the fan controller container, using the login it already has. The password goes
# through the environment (-E), never on a command line another process could read
idrac() {
  # shellcheck disable=SC2016 # expanded by the container's shell, not this one
  docker exec "$FAN_CONTAINER" sh -c 'if [ "$IDRAC_HOST" = local ]; then ipmitool "$@"; else IPMI_PASSWORD="$IDRAC_PASSWORD" ipmitool -I lanplus -H "$IDRAC_HOST" -U "$IDRAC_USERNAME" -E "$@"; fi' sh "$@" 2>/dev/null
}

section "Server"
echo "Vendor:  $(read_file /sys/class/dmi/id/sys_vendor)"
echo "Model:   $(read_file /sys/class/dmi/id/product_name)"
echo "Chassis: $(dmidecode -s chassis-type 2>/dev/null)"
echo "BIOS:    $(read_file /sys/class/dmi/id/bios_version)"
SOCKETS=$(grep '^physical id' /proc/cpuinfo | sort -u | wc -l)
echo "CPUs:    $SOCKETS x $(grep -m1 'model name' /proc/cpuinfo | cut -d: -f2 | sed 's/^ *//')"

section "Fans (iDRAC)"
idrac sdr type fan || echo "Could not reach the iDRAC through container $FAN_CONTAINER"

section "Temperature sensors (iDRAC)"
idrac sdr type temperature

section "PCIe slots (dmidecode)"
# Slot name, what it is, whether something is in it, and the PCI address of what's in it
dmidecode -t 9 2>/dev/null | awk -F': ' '
  /Designation/ { name=$2 }
  /^\tType/ { type=$2 }
  /Current Usage/ { usage=$2 }
  /Bus Address/ { printf "%-22s %-28s %-10s %s\n", name, type, usage, $2 }'

section "PCIe devices (storage, display, network)"
# Class 01 storage, 02 network, 03 display. The slot column comes from the table above
lspci -D -nn 2>/dev/null | grep -E '\[01|\[02|\[03' | while read -r ADDRESS REST; do
  SLOT=$(dmidecode -t 9 2>/dev/null | awk -v a="$ADDRESS" -F': ' '/Designation/{n=$2} /Bus Address/{ if (tolower($2)==tolower(a)) print n }')
  printf "%-14s %-22s %s\n" "$ADDRESS" "${SLOT:-onboard / no slot}" "$REST"
done

section "NVMe drives"
for N in /sys/class/nvme/nvme*; do
  [ -e "$N" ] || continue
  DEVICE=$(readlink -f "$N/device")
  ADDRESS=$(basename "$DEVICE")
  # Behind a PCIe switch or adapter, the slot belongs to the parent bridge
  PARENT=$(basename "$(dirname "$DEVICE")")
  printf "%-8s %-28s serial %-8s at %s (parent %s)\n" "$(basename "$N")" "$(read_file "$N/model")" "$(short_serial "$(read_file "$N/serial")")" "$ADDRESS" "$PARENT"
done

section "Drives (SAS/SATA) with controller and bay"
# Bay comes from the SAS HBA, or the backplane's enclosure (SES), otherwise only the SCSI target is shown
for B in /sys/block/sd*; do
  [ -e "$B" ] || continue
  NAME=$(basename "$B")
  MODEL=$(read_file "$B/device/model")
  SERIAL=$(read_file "$B/device/vpd_pg80" | tr -cd '[:alnum:]-')
  SIZE=$(( $(cat "$B/size") * 512 / 1000000000 ))
  PATH_TO=$(readlink -f "$B/device")
  CONTROLLER=$(echo "$PATH_TO" | grep -oE '[0-9a-f]{4}:[0-9a-f]{2}:[0-9a-f]{2}\.[0-7]' | tail -1)
  TARGET=$(basename "$PATH_TO")
  # Bay number from the SAS HBA (works without a backplane enclosure), else from the enclosure (SES)
  END_DEVICE=$(echo "$PATH_TO" | grep -oE 'end_device-[0-9:]+' | tail -1)
  BAY=$(read_file "/sys/class/sas_device/$END_DEVICE/bay_identifier")
  if [ -z "$BAY" ]; then
    for SLOT in "$B"/device/enclosure_device:*; do
      [ -e "$SLOT" ] && { BAY=${SLOT##*enclosure_device:}; break; }
    done
  fi
  UNRAID=""
  # Unraid's name for the drive (parity, disk1, cache...), matched by device name
  [ -r /var/local/emhttp/disks.ini ] && UNRAID=$(awk -v dev="$NAME" -F'"' '/^\[/{d=$2} /^device=/{ if ($2 == dev) print d }' /var/local/emhttp/disks.ini)
  printf "%-5s %-22s %5s GB  serial %-8s  controller %-12s  scsi %-10s  bay %-10s unraid %s\n" \
    "$NAME" "$MODEL" "$SIZE" "$(short_serial "$SERIAL")" "${CONTROLLER:--}" "$TARGET" "${BAY:--}" "${UNRAID:--}"
done

section "Backplane enclosures (SES)"
for E in /sys/class/enclosure/*; do
  [ -e "$E" ] || continue
  echo "$(basename "$E"): $(read_file "$E/device/vendor") $(read_file "$E/device/model"), $(read_file "$E/components") slots"
done
[ -e /sys/class/enclosure ] && [ -n "$(ls /sys/class/enclosure 2>/dev/null)" ] || echo "None exposed (bays come from the SAS HBA instead, when it reports them)"

section "Other temperature sensors the kernel exposes (hwmon)"
for H in /sys/class/hwmon/hwmon*; do
  DEVICE=$(readlink -f "$H/device" 2>/dev/null)
  printf "%-8s %-12s %s\n" "$(basename "$H")" "$(read_file "$H/name")" "$(basename "${DEVICE:-none}")"
done
