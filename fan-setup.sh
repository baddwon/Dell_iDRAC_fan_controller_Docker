#!/bin/bash

# SPDX-FileCopyrightText: 2020-2026 Tigerblue77 and the Dell iDRAC fan controller Docker image contributors
# SPDX-License-Identifier: AGPL-3.0-only

# fan-setup : finds the devices whose temperature this container can read and writes them to
# DEVICES_CONF, then asks, group by group, whether to use them. Run it inside the container :
#
#   docker exec -it <container> fan-setup            find devices, then answer y/n per group
#   docker exec -it <container> fan-setup --rescan   only find new or removed devices
#   docker exec -it <container> fan-setup --list     show what is found right now, change nothing
#   docker exec <container> fan-setup --profiles                  list the server profiles to load
#   docker exec <container> fan-setup --save-profile <name>       save this setup as a profile
#   docker exec <container> fan-setup --load-profile <name|file>  apply a profile's limits, print its settings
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

# --- server profiles ------------------------------------------------------------------------------
# A profile is one server's tested setup in a file anyone can share : what the server is, the settings
# that go in the container template, and the group limits that go in devices.conf. It never holds a
# serial number or anything else that belongs to one machine. See PROFILE-GUIDE.md
PROFILES_SHIPPED="${PROFILES_SHIPPED:-$APP_DIRECTORY/profiles}"
PROFILES_SAVED="${PROFILES_SAVED:-${DEVICES_CONF%/*}/profiles}"
# The container settings a profile may carry : the curve and the bias, nothing about the iDRAC or the host
readonly PROFILE_SETTINGS="FAN_SPEED HIGH_FAN_SPEED CPU_TEMPERATURE_THRESHOLD_TO_START_LINE_INTERPOLATION CPU_TEMPERATURE_THRESHOLD FAN_SPEED_BIAS FAN_SPEED_BIAS_SIDE FAN_SPEED_BIAS_SPLIT"

# The file a profile name or path stands for, saved ones first
function find_profile() {
  local -r NAME="$1"
  local CANDIDATE
  for CANDIDATE in "$NAME" "$PROFILES_SAVED/$NAME.conf" "$PROFILES_SHIPPED/$NAME.conf"; do
    [ -f "$CANDIDATE" ] && { echo "$CANDIDATE"; return 0; }
  done
  return 1
}

# Prints "section|key|value" for each setting of a profile, sections as written ("server", "settings",
# "group hdd")
function read_profile() {
  local LINE SECTION="" KEY VALUE
  while IFS= read -r LINE || [ -n "$LINE" ]; do
    LINE="${LINE%%#*}"
    LINE=$(trimmed "$LINE")
    [ -n "$LINE" ] || continue
    if [[ "$LINE" =~ ^\[([^]]+)\]$ ]]; then
      SECTION=$(trimmed "${BASH_REMATCH[1]}")
      continue
    fi
    [[ "$LINE" == *=* ]] || continue
    KEY=$(trimmed "${LINE%%=*}")
    VALUE=$(trimmed "${LINE#*=}")
    echo "$SECTION|$KEY|$VALUE"
  done < "$1"
}

function list_profiles() {
  local DIRECTORY FILE MODEL LAYOUT FOUND=false
  for DIRECTORY in "$PROFILES_SAVED" "$PROFILES_SHIPPED"; do
    for FILE in "$DIRECTORY"/*.conf; do
      [ -f "$FILE" ] || continue
      MODEL=$(read_profile "$FILE" | sed -n 's/^server|model|//p')
      LAYOUT=$(read_profile "$FILE" | sed -n 's/^server|layout|//p')
      printf "  %-32s %s%s\n" "$(basename "$FILE" .conf)" "$MODEL" "${LAYOUT:+, $LAYOUT}"
      FOUND=true
    done
  done
  $FOUND || echo "  No profiles yet. Save yours with: fan-setup --save-profile <name>"
}

function save_profile() {
  local -r NAME="$1"
  if ! [[ "$NAME" =~ ^[A-Za-z0-9._-]+$ ]]; then
    echo "A profile name is letters, digits, dots, dashes and underscores, e.g. dell-r730xd-12lff-flexbay"
    return 2
  fi
  load_devices_conf || { echo "No $DEVICES_CONF yet : run fan-setup first"; return 1; }
  mkdir -p "$PROFILES_SAVED" || return 1
  local -r FILE="$PROFILES_SAVED/$NAME.conf"
  local MODEL KEY GROUP
  MODEL=$(read_trimmed "$EXTRA_DEVICES_SYS_ROOT/class/dmi/id/product_name")
  {
    echo "# Fan profile $NAME, saved $(date '+%Y-%m-%d')."
    echo "# Left and right are as you face the front of the server, air flowing front to rear. See PROFILE-GUIDE.md"
    echo ""
    echo "[server]"
    echo "model      = $MODEL"
    echo "layout     =            # e.g. 12 x 3.5\" front, 2 x 2.5\" rear flex bay"
    echo "fans       =            # how many fans: ipmitool sdr type fan"
    echo "fan 1 side =            # left or right, facing the front"
    echo "notes      =            # what you tested, e.g. which fans cool which area"
    echo ""
    echo "[settings]"
    for KEY in $PROFILE_SETTINGS; do
      [ -n "${!KEY:-}" ] && printf "%-53s = %s\n" "$KEY" "${!KEY}"
    done
    for GROUP in $EXTRA_DEVICE_GROUPS; do
      [ -n "${EXTRA_GROUP_START[$GROUP]:-}${EXTRA_GROUP_CRITICAL[$GROUP]:-}" ] || continue
      echo ""
      echo "[group $GROUP]"
      echo "enabled  = ${EXTRA_GROUP_ENABLED[$GROUP]:-no}"
      echo "start    = ${EXTRA_GROUP_START[$GROUP]}"
      echo "critical = ${EXTRA_GROUP_CRITICAL[$GROUP]}"
    done
  } > "$FILE" || return 1
  echo "Saved $FILE"
  echo "Fill in layout, fans, fan 1 side and notes so others can tell whether it fits their server."
}

function load_profile() {
  local FILE
  if ! FILE=$(find_profile "$1"); then
    echo "No profile \"$1\". These are available:"
    list_profiles
    return 1
  fi
  load_devices_conf || { echo "No $DEVICES_CONF yet : run fan-setup first, then load the profile"; return 1; }
  local SECTION KEY VALUE GROUP ERRORS="" SETTINGS="" NOTES=""
  declare -A PROFILE_START=() PROFILE_CRITICAL=() PROFILE_ENABLED=()
  while IFS='|' read -r SECTION KEY VALUE; do
    case "$SECTION" in
      server)
        [ -n "$VALUE" ] && NOTES+="  $KEY: $VALUE"$'\n'
        ;;
      settings)
        if [[ " $PROFILE_SETTINGS " == *" $KEY "* ]]; then
          SETTINGS+="  -e $KEY=$VALUE"$'\n'
        else
          ERRORS+="  [settings] $KEY is not a setting a profile may carry"$'\n'
        fi
        ;;
      "group "*)
        GROUP=${SECTION#group }
        if [[ " $EXTRA_DEVICE_GROUPS " != *" $GROUP "* ]]; then
          ERRORS+="  [$SECTION] is not a group ($EXTRA_DEVICE_GROUPS)"$'\n'
          continue
        fi
        case "$KEY" in
          enabled) [[ "$VALUE" =~ ^(yes|no)$ ]] && PROFILE_ENABLED[$GROUP]=$VALUE || ERRORS+="  [$SECTION] enabled must be yes or no"$'\n' ;;
          start) [[ "$VALUE" =~ ^[0-9]+$ ]] && PROFILE_START[$GROUP]=$VALUE || ERRORS+="  [$SECTION] start must be a whole °C"$'\n' ;;
          critical) [[ "$VALUE" =~ ^[0-9]+$ ]] && PROFILE_CRITICAL[$GROUP]=$VALUE || ERRORS+="  [$SECTION] critical must be a whole °C"$'\n' ;;
          *) ERRORS+="  [$SECTION] $KEY is not a group setting (enabled, start, critical)"$'\n' ;;
        esac
        ;;
      *) ERRORS+="  [$SECTION] is not a profile section (server, settings, group <name>)"$'\n' ;;
    esac
  done <<< "$(read_profile "$FILE")"
  for GROUP in "${!PROFILE_START[@]}" "${!PROFILE_CRITICAL[@]}"; do
    local S=${PROFILE_START[$GROUP]:-${EXTRA_GROUP_START[$GROUP]:-0}} C=${PROFILE_CRITICAL[$GROUP]:-${EXTRA_GROUP_CRITICAL[$GROUP]:-0}}
    (( S < C )) || ERRORS+="  [group $GROUP] start ($S°C) must be below critical ($C°C)"$'\n'
  done
  if [ -n "$ERRORS" ]; then
    printf "%s is not a valid profile, nothing was changed:\n%s" "$FILE" "$ERRORS"
    return 1
  fi
  for GROUP in "${!PROFILE_START[@]}"; do EXTRA_GROUP_START[$GROUP]=${PROFILE_START[$GROUP]}; done
  for GROUP in "${!PROFILE_CRITICAL[@]}"; do EXTRA_GROUP_CRITICAL[$GROUP]=${PROFILE_CRITICAL[$GROUP]}; done
  for GROUP in "${!PROFILE_ENABLED[@]}"; do EXTRA_GROUP_ENABLED[$GROUP]=${PROFILE_ENABLED[$GROUP]}; done
  write_devices_conf
  echo "Loaded $FILE"
  [ -n "$NOTES" ] && printf "%s" "$NOTES"
  local THIS_MODEL PROFILE_MODEL
  THIS_MODEL=$(read_trimmed "$EXTRA_DEVICES_SYS_ROOT/class/dmi/id/product_name")
  PROFILE_MODEL=$(read_profile "$FILE" | sed -n 's/^server|model|//p')
  if [ -n "$THIS_MODEL" ] && [ -n "$PROFILE_MODEL" ] && [ "$THIS_MODEL" != "$PROFILE_MODEL" ]; then
    echo "Note: this profile was made on a $PROFILE_MODEL, this server is a $THIS_MODEL."
  fi
  echo "Group limits written to $DEVICES_CONF : the controller uses them on its next check."
  if [ -n "$SETTINGS" ]; then
    echo "Set these in your container template (they can't be changed from inside the container), then recreate it:"
    printf "  -e EXTRA_DEVICES=true\n%s" "$SETTINGS"
  fi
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
  --profiles)
    list_profiles
    exit 0
    ;;
  --save-profile)
    save_profile "${2:-}"
    exit
    ;;
  --load-profile)
    load_profile "${2:-}"
    exit
    ;;
  "") ;;
  *)
    echo "Usage: fan-setup [--list | --rescan | --profiles | --save-profile <name> | --load-profile <name or file>]"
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
