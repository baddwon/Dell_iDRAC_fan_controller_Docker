#!/bin/bash

# SPDX-FileCopyrightText: 2020-2026 Tigerblue77 and the Dell iDRAC fan controller Docker image contributors
# SPDX-License-Identifier: AGPL-3.0-only

# fan-setup : finds the devices whose temperature this container can read and writes them to
# DEVICES_CONF, then asks, group by group, whether to use them. Run it inside the container :
#
#   docker exec -it <container> fan-setup            find devices, then answer y/n per group
#   docker exec -it <container> fan-setup --rescan   only find new or removed devices
#   docker exec -it <container> fan-setup --list     show what is found right now, change nothing
#
# The running controller picks up DEVICES_CONF changes on its next check.

APP_DIRECTORY="$(readlink -f "${BASH_SOURCE[0]}")"
APP_DIRECTORY="${APP_DIRECTORY%/*}"
[ -r "$APP_DIRECTORY/extra_devices.sh" ] || APP_DIRECTORY=/app
# shellcheck source=extra_devices.sh
source "$APP_DIRECTORY/extra_devices.sh"

function print_discovered_devices() {
  printf "  %-34s %-6s %-22s %-24s %8s %9s\n" "ID" "GROUP" "NAME" "MODEL" "NOW" "PUBLISHED"
  local ID GROUP NAME MODEL SOURCE CRITICAL START TEMPERATURE
  while IFS='|' read -r ID GROUP NAME MODEL SOURCE CRITICAL START TEMPERATURE; do
    [ -n "$ID" ] || continue
    [[ "$TEMPERATURE" =~ ^[0-9]+$ ]] && TEMPERATURE="${TEMPERATURE}°C"
    printf "  %-34s %-6s %-22s %-24s %8s %9s\n" "$ID" "$GROUP" "${NAME:0:22}" "${MODEL:0:24}" "${TEMPERATURE:--}" "${CRITICAL:+${CRITICAL}°C}"
  done <<< "$(discover_extra_devices)"
}

case "${1:-}" in
  --list)
    print_discovered_devices
    exit 0
    ;;
  --rescan)
    rescan_extra_devices
    echo "Written to $DEVICES_CONF"
    exit 0
    ;;
  "") ;;
  *)
    echo "Usage: fan-setup [--list | --rescan]"
    exit 2
    ;;
esac

echo "Devices this container can read:"
print_discovered_devices
echo ""
rescan_extra_devices | sed 's/^/  /'
load_devices_conf

NEEDS_EDITING=false
for GROUP in $EXTRA_DEVICE_GROUPS; do
  MEMBERS=""
  for ID in "${EXTRA_DEVICE_IDS[@]}"; do
    [ "${EXTRA_DEVICE_GROUP[$ID]}" == "$GROUP" ] && [ "${EXTRA_DEVICE_STATUS[$ID]:-present}" == present ] && MEMBERS+="${MEMBERS:+, }${EXTRA_DEVICE_NAME[$ID]}"
  done
  [ -n "$MEMBERS" ] || continue
  START="${EXTRA_GROUP_START[$GROUP]}"; CRITICAL="${EXTRA_GROUP_CRITICAL[$GROUP]}"
  echo ""
  echo "$(extra_device_group_title "$GROUP"): $MEMBERS"
  echo "  start ${START}°C, critical ${CRITICAL}°C, currently ${EXTRA_GROUP_ENABLED[$GROUP]:-no}"
  read -r -p "  Let this group drive the fans with these limits? [y/n] " ANSWER
  case "$ANSWER" in
    y|Y|yes) EXTRA_GROUP_ENABLED[$GROUP]=yes ;;
    *) EXTRA_GROUP_ENABLED[$GROUP]=no; NEEDS_EDITING=true ;;
  esac
done
write_devices_conf

if $NEEDS_EDITING; then
  read -r -p "Open $DEVICES_CONF to adjust limits or single devices? [y/n] " ANSWER
  if [[ "$ANSWER" =~ ^(y|Y|yes)$ ]]; then
    if command -v "${EDITOR:-nano}" > /dev/null; then
      # The image sets no locale, and nano shows "°" as blanks without a UTF-8 one
      LC_ALL=C.UTF-8 "${EDITOR:-nano}" "$DEVICES_CONF"
    else
      echo "No editor in this container : edit $DEVICES_CONF from the host (it is in your mapped config folder)"
    fi
  fi
fi
echo "Saved $DEVICES_CONF. The controller picks it up on its next check, and only when EXTRA_DEVICES=true."
