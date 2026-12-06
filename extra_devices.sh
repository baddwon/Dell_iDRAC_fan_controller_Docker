#!/bin/bash

# SPDX-FileCopyrightText: 2020-2026 Tigerblue77 and the Dell iDRAC fan controller Docker image contributors
# SPDX-License-Identifier: AGPL-3.0-only

# Extra devices : drives, NVMe, GPUs and other PCIe cards whose temperature feeds the controller's own
# fan curve. An integration, not a second controller :
#
#   - EXTRA_DEVICES=false (the default) leaves the controller exactly as it is without this file.
#   - Each enabled device has two points, START and CRITICAL, placed on the CPU scale :
#     START on CPU_TEMPERATURE_THRESHOLD_TO_START_LINE_INTERPOLATION, CRITICAL on CPU_TEMPERATURE_THRESHOLD.
#     The hottest of the CPUs and of those placed readings is what the HIGH_FAN_SPEED ramp follows.
#   - A device at or above its CRITICAL hands the fans to Dell, as a CPU over its threshold does.
#   - The CPUs keep the last word : their own reading and their own threshold are never changed.
#   - Hysteresis : a rise applies at once ; a fall must hold EXTRA_DEVICES_STEP_DOWN_DELAY seconds, then
#     the device reading handed to the curve drops by EXTRA_DEVICES_STEP_DOWN_DEGREES, and so on.
#   - An enabled device whose temperature can no longer be read raises the fan speed by
#     EXTRA_DEVICES_MISSING_DEVICE_STEP percent on every check, up to 100%, until it reads again or a
#     rescan marks it missing.
#
# The settings live in five plain files next to DEVICES_CONF (see "the configuration files" below),
# written by "fan-setup" and edited by hand or through it. Kept out of functions.sh so a fork carrying
# it merges upstream cleanly.

# The single settings file of earlier versions : converted on first start, and its folder (/config)
# holds the files that replace it
DEVICES_CONF="${DEVICES_CONF:-/config/devices.conf}"
EXTRA_DEVICES_SYS_ROOT="${EXTRA_DEVICES_SYS_ROOT:-/sys}"
UNRAID_EMHTTP="${UNRAID_EMHTTP:-/unraid/emhttp}"
EXTRA_DEVICES_STEP_DOWN_DELAY="${EXTRA_DEVICES_STEP_DOWN_DELAY:-300}"
EXTRA_DEVICES_STEP_DOWN_DEGREES="${EXTRA_DEVICES_STEP_DOWN_DEGREES:-3}"
EXTRA_DEVICES_MISSING_DEVICE_STEP="${EXTRA_DEVICES_MISSING_DEVICE_STEP:-10}"
# Unraid rewrites disks.ini every poll (Settings > Disk Settings > Tunable (poll_attributes)) : older than
# this, its readings are not trusted
EXTRA_DEVICES_UNRAID_MAX_AGE="${EXTRA_DEVICES_UNRAID_MAX_AGE:-300}"

# The four types of device, and the group each one starts in : type -> "CRITICAL SPAN", the CRITICAL
# used when no device publishes one, and how far below CRITICAL the START sits by default
function extra_device_group_defaults() {
  case "$1" in
    hdd)   echo "55 20" ;;
    nvme)  echo "75 25" ;;
    gpu)   echo "90 30" ;;
    other) echo "90 30" ;;
  esac
}

readonly EXTRA_DEVICE_TYPES="hdd nvme gpu other"

function extra_device_group_title() {
  case "$1" in
    hdd)   echo "Hard drives (SATA and SAS)" ;;
    nvme)  echo "NVMe drives" ;;
    gpu)   echo "GPUs" ;;
    other) echo "Other PCIe devices" ;;
  esac
}

function extra_device_group_column_title() {
  case "$1" in
    hdd)   echo "HDD" ;;
    nvme)  echo "NVMe" ;;
    gpu)   echo "GPU" ;;
    other) echo "Other" ;;
  esac
}

function is_extra_devices_enabled() {
  [ "${EXTRA_DEVICES:-false}" == "true" ]
}

# --- reading the hardware -------------------------------------------------------------------------

function trimmed() {
  local VALUE="$1"
  VALUE="${VALUE#"${VALUE%%[![:space:]]*}"}"
  echo "${VALUE%"${VALUE##*[![:space:]]}"}"
}

# A sysfs attribute, printable characters only, without surrounding spaces
function read_trimmed() {
  local VALUE
  [ -r "$1" ] || return 0
  VALUE=$(tr -dc '[:print:]' < "$1" 2>/dev/null) || return 0
  trimmed "$VALUE"
}

# The hwmon directory whose device is the given sysfs device path, or nothing
function hwmon_directory_of_device() {
  local -r DEVICE="$(readlink -f "$1" 2>/dev/null)"
  local DIRECTORY
  for DIRECTORY in "$EXTRA_DEVICES_SYS_ROOT"/class/hwmon/*; do
    [ "$(readlink -f "$DIRECTORY/device" 2>/dev/null)" == "$DEVICE" ] && { echo "$DIRECTORY"; return; }
  done
}

# The hottest temp*_input of an hwmon directory, in whole °C
function hwmon_hottest_temperature() {
  local INPUT RAW HOTTEST=""
  for INPUT in "$1"/temp*_input; do
    RAW=$(cat "$INPUT" 2>/dev/null) || continue
    [[ "$RAW" =~ ^-?[0-9]+$ ]] || continue
    RAW=$((RAW / 1000))
    if [ -z "$HOTTEST" ] || (( RAW > HOTTEST )); then HOTTEST=$RAW; fi
  done
  echo "$HOTTEST"
}

# The lowest limit an hwmon directory publishes in a given attribute (crit, max), in whole °C
function hwmon_lowest_limit() {
  local FILE RAW LOWEST=""
  for FILE in "$1"/temp*_"$2"; do
    RAW=$(cat "$FILE" 2>/dev/null) || continue
    if ! [[ "$RAW" =~ ^[0-9]+$ ]] || (( RAW <= 0 )); then continue; fi
    RAW=$((RAW / 1000))
    if [ -z "$LOWEST" ] || (( RAW < LOWEST )); then LOWEST=$RAW; fi
  done
  echo "$LOWEST"
}

# One line per drive Unraid knows : name|id|temperature. Empty slots (no id) and the flash drive are left
# out, the flash never reporting a temperature
function unraid_disks() {
  local -r INI="$UNRAID_EMHTTP/disks.ini"
  [ -r "$INI" ] || return 0
  awk '
    function flush() { if (name != "" && id != "" && name != "flash") print name "|" id "|" temp }
    /^\[/ { flush(); name=$0; gsub(/^\["?|"?\]$/, "", name); id=""; temp=""; next }
    /^id=/ { id=$0; sub(/^id="/, "", id); sub(/"$/, "", id) }
    /^temp=/ { temp=$0; sub(/^temp="/, "", temp); sub(/"$/, "", temp) }
    END { flush() }' "$INI"
}

function unraid_disks_age() {
  local MODIFIED
  MODIFIED=$(stat -c %Y "$UNRAID_EMHTTP/disks.ini" 2>/dev/null) || return
  local NOW
  NOW=$(extra_devices_now)
  echo $(( NOW - MODIFIED ))
}

function extra_devices_now() {
  date +%s
}

# The serial inside one of Unraid's ids, "<model>_<serial>" or "<model>_<serial>_<wwn>" : the last field
# once a trailing WWN (a long hexadecimal number) is dropped. Used only when sysfs names no serial
function serial_from_unraid_id() {
  local ID="$1"
  local -r LAST="${ID##*_}"
  if [[ "$ID" == *_*_* && "$LAST" =~ ^[0-9a-fA-F]{15,}$ ]]; then ID="${ID%_*}"; fi
  echo "${ID##*_}"
}

# The "Drive Trip Temperature" a SAS drive publishes, from Unraid's SMART cache
function unraid_drive_trip_temperature() {
  sed -n 's/^Drive Trip Temperature:[[:space:]]*\([0-9]\{1,3\}\) C.*/\1/p' "$UNRAID_EMHTTP/smart/$1" 2>/dev/null | head -1
}

# The bay a drive sits in, as its SAS controller numbers it (/sys/class/sas_device, no backplane
# enclosure needed), or nothing. Usage : drive_bay /sys/block/sdX
function drive_bay() {
  local -r DEVICE="$(readlink -f "$1/device" 2>/dev/null)"
  [[ "$DEVICE" == */end_device-* ]] || return 0
  # The last end device on the path is the drive's own, past any expander
  local END_DEVICE="${DEVICE##*/end_device-}"
  END_DEVICE="end_device-${END_DEVICE%%/*}"
  local BAY
  BAY=$(read_trimmed "$EXTRA_DEVICES_SYS_ROOT/class/sas_device/$END_DEVICE/bay_identifier")
  [[ "$BAY" =~ ^[0-9]+$ ]] && echo "$BAY"
  return 0
}

# --- discovery ------------------------------------------------------------------------------------

# The CPU port (PCIe root port) a device hangs off, from its path in /sys : the one component right
# under the root complex, however many switches, risers and carriers sit between. A slot is wired to
# the same port on every server of a model, so the port says which slot a card is in.
# Usage : root_port /sys/devices/pci0000:80/0000:80:02.0/0000:82:00.0/... -> 0000:80:02.0
function root_port() {
  [[ "$1" =~ /pci[0-9a-f]{4}:[0-9a-f]{2}/([0-9a-f]{4}:[0-9a-f]{2}:[0-9a-f]{2}\.[0-7]) ]] && echo "${BASH_REMATCH[1]}"
  return 0
}

# Every device this container can read a temperature of, one per line :
#   id|type|name|model|source|published critical|published start|current temperature|bay|port
# id is serial:<serial> for drives and pci:<address> for cards, which survive a reboot and a slot change.
# A drive that both hwmon and Unraid report (an NVMe pool) is listed once, read from hwmon, named by Unraid
function discover_extra_devices() {
  local -A SEEN=()
  local -A UNRAID_NAME_OF_SERIAL=()
  local LINE NAME ID TEMPERATURE SERIAL CONTROLLER HWMON MODEL CRITICAL PORT

  # Serials sysfs knows, to find them inside Unraid's "model_serial[_wwn]" ids
  local -a KNOWN_SERIALS=()
  for CONTROLLER in "$EXTRA_DEVICES_SYS_ROOT"/class/nvme/nvme*; do
    [ -r "$CONTROLLER/serial" ] && KNOWN_SERIALS+=("$(read_trimmed "$CONTROLLER/serial")")
  done
  # and the bay each of those drives sits in
  local -A BAY_OF_SERIAL=()
  local BLOCK BAY
  for BLOCK in "$EXTRA_DEVICES_SYS_ROOT"/block/sd*; do
    [ -r "$BLOCK/device/vpd_pg80" ] || continue
    SERIAL=$(read_trimmed "$BLOCK/device/vpd_pg80")
    KNOWN_SERIALS+=("$SERIAL")
    BAY=$(drive_bay "$BLOCK")
    [ -n "$BAY" ] && BAY_OF_SERIAL[$SERIAL]=$BAY
  done

  while IFS='|' read -r NAME ID TEMPERATURE; do
    [ -n "$NAME" ] || continue
    SERIAL=""
    for LINE in "${KNOWN_SERIALS[@]}"; do
      [ -n "$LINE" ] && [[ "$ID" == *"$LINE"* ]] && { SERIAL=$LINE; break; }
    done
    [ -n "$SERIAL" ] || SERIAL=$(serial_from_unraid_id "$ID")
    UNRAID_NAME_OF_SERIAL[$SERIAL]=$NAME
  done <<< "$(unraid_disks)"

  # NVMe : hwmon gives the temperature and both limits
  for CONTROLLER in "$EXTRA_DEVICES_SYS_ROOT"/class/nvme/nvme*; do
    [ -r "$CONTROLLER/serial" ] || continue
    SERIAL=$(read_trimmed "$CONTROLLER/serial")
    MODEL=$(read_trimmed "$CONTROLLER/model")
    HWMON=$(hwmon_directory_of_device "$CONTROLLER/device")
    [ -n "$HWMON" ] || HWMON=$(hwmon_directory_of_device "$CONTROLLER")
    [ -n "$HWMON" ] || continue
    CRITICAL=$(hwmon_lowest_limit "$HWMON" crit)
    NAME="${UNRAID_NAME_OF_SERIAL[$SERIAL]:-$(basename "$CONTROLLER")}"
    TEMPERATURE=$(hwmon_hottest_temperature "$HWMON")
    PORT=$(readlink -f "$CONTROLLER")
    PORT=$(root_port "$PORT")
    echo "serial:$SERIAL|nvme|$NAME|$MODEL|hwmon|$CRITICAL||$TEMPERATURE||$PORT"
    SEEN[$SERIAL]=1
  done

  # GPUs and other PCIe cards : any hwmon chip sitting on a PCI device other than storage
  local DIRECTORY DEVICE CLASS ADDRESS GROUP CHIP
  for DIRECTORY in "$EXTRA_DEVICES_SYS_ROOT"/class/hwmon/*; do
    DEVICE=$(readlink -f "$DIRECTORY/device" 2>/dev/null) || continue
    CLASS=$(cat "$DEVICE/class" 2>/dev/null) || continue
    ADDRESS=$(basename "$DEVICE")
    [[ "$ADDRESS" =~ ^[0-9a-f]{4}:[0-9a-f]{2}:[0-9a-f]{2}\.[0-7]$ ]] || continue
    case "$CLASS" in
      0x03*) GROUP=gpu ;;
      0x01*) continue ;;
      *) GROUP=other ;;
    esac
    [ -n "$(hwmon_hottest_temperature "$DIRECTORY")" ] || continue
    CHIP=$(read_trimmed "$DIRECTORY/name")
    CRITICAL=$(hwmon_lowest_limit "$DIRECTORY" crit)
    TEMPERATURE=$(hwmon_hottest_temperature "$DIRECTORY")
    echo "pci:$ADDRESS|$GROUP|$CHIP ($ADDRESS)|$CHIP|hwmon|$CRITICAL||$TEMPERATURE||$(root_port "$DEVICE")"
  done

  # Hard drives : Unraid's own readings, and the trip temperature a SAS drive publishes
  while IFS='|' read -r NAME ID TEMPERATURE; do
    [ -n "$NAME" ] || continue
    SERIAL=""
    for LINE in "${KNOWN_SERIALS[@]}"; do
      [ -n "$LINE" ] && [[ "$ID" == *"$LINE"* ]] && { SERIAL=$LINE; break; }
    done
    [ -n "$SERIAL" ] || SERIAL=$(serial_from_unraid_id "$ID")
    [ -n "${SEEN[$SERIAL]:-}" ] && continue
    SEEN[$SERIAL]=1
    MODEL=${ID%%_"$SERIAL"*}
    [ "$TEMPERATURE" == "*" ] && TEMPERATURE="spun down"
    echo "serial:$SERIAL|hdd|$NAME|$MODEL|unraid|$(unraid_drive_trip_temperature "$NAME")||$TEMPERATURE|${BAY_OF_SERIAL[$SERIAL]:-}|"
  done <<< "$(unraid_disks)"
}

# --- the configuration files ----------------------------------------------------------------------
# Five plain files in FAN_CONFIG_DIRECTORY, each with one job :
#
#   server.conf    where things plug in : bays, PCIe slots, and zones (places sharing an air lane)
#   groups.conf    how hot each group of devices may get, one line per group
#   fans.conf      which fans each zone drives, and its bias, one line per zone
#   devices.list   every device found, one line each. Written by fan-setup, read by everything
#   test.state     a running fan test. Written by fan-test, the only file the controller writes
#
# They replace DEVICES_CONF (the single file of earlier versions), converted once by convert_devices_conf.
# The controller keeps them parsed in memory and reads them again only when one changes.

function set_fan_config_paths() {
  FAN_CONFIG_DIRECTORY="${DEVICES_CONF%/*}"
  SERVER_CONF="$FAN_CONFIG_DIRECTORY/server.conf"
  GROUPS_CONF="$FAN_CONFIG_DIRECTORY/groups.conf"
  FANS_CONF="$FAN_CONFIG_DIRECTORY/fans.conf"
  DEVICES_LIST="$FAN_CONFIG_DIRECTORY/devices.list"
  FAN_TEST_STATE="$FAN_CONFIG_DIRECTORY/test.state"
}
set_fan_config_paths

# Prints "section|key|value|note" for each "key = value" line : "[name]" starts a section, "#" a note.
# Usage : read_config_lines FILE
function read_config_lines() {
  local LINE SECTION="" KEY VALUE NOTE
  while IFS= read -r LINE || [ -n "$LINE" ]; do
    NOTE=""
    if [[ "$LINE" == *"#"* ]]; then
      NOTE=$(trimmed "${LINE#*#}")
      LINE=${LINE%%#*}
    fi
    LINE=$(trimmed "$LINE")
    [ -n "$LINE" ] || continue
    if [[ "$LINE" =~ ^\[([^]]+)\]$ ]]; then
      SECTION=$(trimmed "${BASH_REMATCH[1]}")
      continue
    fi
    [[ "$LINE" == *=* ]] || continue
    KEY=$(trimmed "${LINE%%=*}")
    VALUE=$(trimmed "${LINE#*=}")
    echo "$SECTION|$KEY|$VALUE|$NOTE"
  done < "$1"
}

# What changed since the last load : one modification time per file
function fan_config_signature() {
  stat -c %Y "$SERVER_CONF" "$GROUPS_CONF" "$FANS_CONF" "$DEVICES_LIST" "$FAN_TEST_STATE" 2>/dev/null | tr '\n' ' '
}

# Empties every map the files fill
function clear_fan_config() {
  declare -ga EXTRA_GROUP_NAMES=() EXTRA_DEVICE_IDS=() EXTRA_ZONE_NAMES=() SERVER_BAY_AREAS=() SERVER_SLOT_NAMES=()
  declare -gA EXTRA_GROUP_ENABLED=() EXTRA_GROUP_START=() EXTRA_GROUP_CRITICAL=() EXTRA_GROUP_MODEL=() EXTRA_GROUP_NOTE=()
  declare -gA EXTRA_DEVICE_TYPE=() EXTRA_DEVICE_GROUP=() EXTRA_DEVICE_NAME=() EXTRA_DEVICE_MODEL=() \
    EXTRA_DEVICE_SOURCE=() EXTRA_DEVICE_ENABLED=() EXTRA_DEVICE_START=() EXTRA_DEVICE_CRITICAL=() \
    EXTRA_DEVICE_PUBLISHED_CRITICAL=() EXTRA_DEVICE_STATUS=() EXTRA_DEVICE_BAY=() EXTRA_DEVICE_PORT=()
  declare -gA EXTRA_ZONE_BAYS=() EXTRA_ZONE_SLOTS=() EXTRA_ZONE_CPUS=() EXTRA_ZONE_DEVICES=() EXTRA_ZONE_NOTE=() \
    EXTRA_ZONE_FANS=() EXTRA_ZONE_BIAS=() EXTRA_ZONE_FANS_NOTE=()
  declare -gA SERVER_SETTING=() SERVER_FAN_POSITION=() SERVER_BAYS=() SERVER_BAY_NOTE=() SERVER_SLOT_PORTS=() SERVER_SLOT_NOTE=()
  declare -gA FAN_TEST_FANS=()
  FAN_TEST_ENABLED=no
  FAN_TEST_ENDS=""
  FAN_CONFIG_PROBLEMS=""
}

# Adds ZONE to EXTRA_ZONE_NAMES once
function add_zone_name() {
  [[ " ${EXTRA_ZONE_NAMES[*]} " == *" $1 "* ]] || EXTRA_ZONE_NAMES+=("$1")
}

# A zone's places, "bays 12 13, slot 6, cpu 2, cache" : bays, slots and CPUs by number or name, anything
# else a device by name. Usage : parse_zone_places ZONE "places"
function parse_zone_places() {
  local -r ZONE="$1"
  local ITEM WORDS
  local -a ITEMS=()
  IFS=',' read -r -a ITEMS <<< "$2"
  for ITEM in "${ITEMS[@]}"; do
    ITEM=$(trimmed "$ITEM")
    [ -n "$ITEM" ] || continue
    WORDS=""
    [[ "$ITEM" == *" "* ]] && WORDS=${ITEM#* }
    case "${ITEM%% *}" in
      bay|bays) EXTRA_ZONE_BAYS[$ZONE]+="${EXTRA_ZONE_BAYS[$ZONE]:+ }${WORDS:-?}" ;;
      slot|slots) EXTRA_ZONE_SLOTS[$ZONE]+="${EXTRA_ZONE_SLOTS[$ZONE]:+ }${WORDS:-?}" ;;
      cpu|cpus) EXTRA_ZONE_CPUS[$ZONE]+="${EXTRA_ZONE_CPUS[$ZONE]:+ }${WORDS:-?}" ;;
      *) EXTRA_ZONE_DEVICES[$ZONE]+="${EXTRA_ZONE_DEVICES[$ZONE]:+ }$ITEM" ;;
    esac
  done
}

# The places of a zone as server.conf writes them : "bays 12 13, slot 6, cpu 2, cache"
function zone_places_text() {
  local -r ZONE="$1"
  local TEXT="" WORD
  if [ -n "${EXTRA_ZONE_BAYS[$ZONE]:-}" ]; then
    [[ "${EXTRA_ZONE_BAYS[$ZONE]}" == *" "* ]] && TEXT="bays " || TEXT="bay "
    TEXT+="${EXTRA_ZONE_BAYS[$ZONE]}"
  fi
  [ -n "${EXTRA_ZONE_SLOTS[$ZONE]:-}" ] && TEXT+="${TEXT:+, }slot ${EXTRA_ZONE_SLOTS[$ZONE]}"
  [ -n "${EXTRA_ZONE_CPUS[$ZONE]:-}" ] && TEXT+="${TEXT:+, }cpu ${EXTRA_ZONE_CPUS[$ZONE]}"
  for WORD in ${EXTRA_ZONE_DEVICES[$ZONE]:-}; do TEXT+="${TEXT:+, }$WORD"; done
  echo "$TEXT"
}

# What is wrong in a group line ("yes 40 55 : model ST600*"), or nothing
function group_line_problem() {
  local ENABLED START CRITICAL EXTRA
  read -r ENABLED START CRITICAL EXTRA <<< "${1%%:*}"
  if ! [[ "$ENABLED" =~ ^(yes|no)$ ]]; then echo "the first word must be yes or no"
  elif ! [[ "$START" =~ ^[0-9]+$ && "$CRITICAL" =~ ^[0-9]+$ ]]; then echo "start and critical must be whole °C"
  elif (( 10#$START >= 10#$CRITICAL )); then echo "start ($START°C) must be below critical ($CRITICAL°C)"
  elif [ -n "$EXTRA" ]; then echo "\"$EXTRA\" : expected \"use start critical\", then \": model <name>\""
  elif [[ "$1" == *:* ]] && ! [[ "$(trimmed "${1#*:}")" =~ ^model\ +[^\ ] ]]; then echo "after \":\" only \"model <name>\" is known"
  fi
}

# One groups.conf line into the maps. Usage : set_group_line NAME VALUE [NOTE]
function set_group_line() {
  local -r NAME="$1" VALUE="$2"
  local ENABLED START CRITICAL
  read -r ENABLED START CRITICAL _ <<< "${VALUE%%:*}"
  [[ " ${EXTRA_GROUP_NAMES[*]} " == *" $NAME "* ]] || EXTRA_GROUP_NAMES+=("$NAME")
  EXTRA_GROUP_ENABLED[$NAME]=$ENABLED; EXTRA_GROUP_START[$NAME]=$((10#$START)); EXTRA_GROUP_CRITICAL[$NAME]=$((10#$CRITICAL))
  EXTRA_GROUP_MODEL[$NAME]=""
  if [[ "$VALUE" == *:* ]]; then
    local MODEL
    MODEL=$(trimmed "${VALUE#*:}")
    EXTRA_GROUP_MODEL[$NAME]=$(trimmed "${MODEL#model }")
  fi
  EXTRA_GROUP_NOTE[$NAME]=${3:-}
}

# What is wrong in a fans.conf line ("fans 1 2 : bias 10"), or nothing
function zone_fans_line_problem() {
  local PART N FANS=false
  local -a PARTS
  IFS=':' read -r -a PARTS <<< "$1"
  for PART in "${PARTS[@]}"; do
    PART=$(trimmed "$PART")
    case "$PART" in
      fan\ *|fans\ *)
        FANS=true
        for N in $(zone_numbers "${PART#* }"); do
          [[ "$N" =~ ^[0-9]+$ ]] || { echo "fans must be numbers or ranges, e.g. 1 2 or 1-2 (not ${N#bad:})"; return; }
        done
        ;;
      bias\ *)
        N=$(trimmed "${PART#bias}")
        if ! [[ "$N" =~ ^[0-9]+$ ]] || (( 10#$N > MAXIMUM_FAN_SPEED_BIAS )); then echo "bias must be 0 to $MAXIMUM_FAN_SPEED_BIAS"; return; fi
        ;;
      *) echo "\"$PART\" : expected \"fans <numbers>\" and \"bias <points>\""; return ;;
    esac
  done
  $FANS || echo "no \"fans <numbers>\""
}

# One fans.conf line into the maps. Usage : set_zone_fans_line ZONE VALUE [NOTE]
function set_zone_fans_line() {
  local -r ZONE="$1"
  local PART
  local -a PARTS
  add_zone_name "$ZONE"
  EXTRA_ZONE_FANS[$ZONE]=""; EXTRA_ZONE_BIAS[$ZONE]=""
  IFS=':' read -r -a PARTS <<< "$2"
  for PART in "${PARTS[@]}"; do
    PART=$(trimmed "$PART")
    case "$PART" in
      fan\ *|fans\ *) EXTRA_ZONE_FANS[$ZONE]=$(trimmed "${PART#* }") ;;
      bias\ *) EXTRA_ZONE_BIAS[$ZONE]=$(trimmed "${PART#bias}") ;;
    esac
  done
  EXTRA_ZONE_FANS_NOTE[$ZONE]=${3:-}
}

# One server.conf line into the maps. Usage : set_server_line SECTION KEY VALUE [NOTE]
function set_server_line() {
  local -r SECTION="$1" VALUE="$3" NOTE="${4:-}"
  local KEY="$2"
  case "$SECTION" in
    server) SERVER_SETTING[$KEY]=$VALUE ;;
    fans) [[ "$KEY" =~ ^fan\ +([0-9]+)$ ]] && SERVER_FAN_POSITION[${BASH_REMATCH[1]}]=$VALUE ;;
    bays)
      [[ " ${SERVER_BAY_AREAS[*]} " == *" $KEY "* ]] || SERVER_BAY_AREAS+=("$KEY")
      SERVER_BAYS[$KEY]=$VALUE; SERVER_BAY_NOTE[$KEY]=$NOTE
      ;;
    slots)
      KEY=$(trimmed "${KEY#slot}")
      [[ " ${SERVER_SLOT_NAMES[*]} " == *" $KEY "* ]] || SERVER_SLOT_NAMES+=("$KEY")
      SERVER_SLOT_PORTS[$KEY]=$VALUE; SERVER_SLOT_NOTE[$KEY]=$NOTE
      ;;
    zones)
      add_zone_name "$KEY"
      EXTRA_ZONE_BAYS[$KEY]=""; EXTRA_ZONE_SLOTS[$KEY]=""; EXTRA_ZONE_CPUS[$KEY]=""; EXTRA_ZONE_DEVICES[$KEY]=""
      parse_zone_places "$KEY" "$VALUE"
      EXTRA_ZONE_NOTE[$KEY]=$NOTE
      ;;
  esac
}

# Loads every file there is into the EXTRA_*, SERVER_* and FAN_TEST_* maps. A line that makes no sense
# is left out and named in FAN_CONFIG_PROBLEMS. Fails when there is no devices.list yet : nothing was
# set up
function load_fan_config() {
  clear_fan_config
  [ -r "$DEVICES_LIST" ] || return 1
  local SECTION KEY VALUE NOTE PROBLEM
  if [ -r "$SERVER_CONF" ]; then
    while IFS='|' read -r SECTION KEY VALUE NOTE; do
      [ -n "$KEY" ] && set_server_line "$SECTION" "$KEY" "$VALUE" "$NOTE"
    done <<< "$(read_config_lines "$SERVER_CONF")"
  fi
  if [ -r "$GROUPS_CONF" ]; then
    while IFS='|' read -r SECTION KEY VALUE NOTE; do
      [ "$SECTION" == groups ] || continue
      PROBLEM=$(group_line_problem "$VALUE")
      if [ -n "$PROBLEM" ]; then FAN_CONFIG_PROBLEMS+="groups.conf $KEY: $PROBLEM"$'\n'; continue; fi
      set_group_line "$KEY" "$VALUE" "$NOTE"
    done <<< "$(read_config_lines "$GROUPS_CONF")"
  fi
  if [ -r "$FANS_CONF" ]; then
    while IFS='|' read -r SECTION KEY VALUE NOTE; do
      [ "$SECTION" == zones ] || continue
      PROBLEM=$(zone_fans_line_problem "$VALUE")
      if [ -n "$PROBLEM" ]; then FAN_CONFIG_PROBLEMS+="fans.conf $KEY: $PROBLEM"$'\n'; continue; fi
      set_zone_fans_line "$KEY" "$VALUE" "$NOTE"
    done <<< "$(read_config_lines "$FANS_CONF")"
  fi
  local LINE ID TYPE GROUP NAME BAY PORT LIMIT STATUS OWN MODEL SOURCE WORD
  while IFS= read -r LINE || [ -n "$LINE" ]; do
    [[ "$LINE" =~ ^[[:space:]]*(#|$) ]] && continue
    IFS='|' read -r NAME TYPE GROUP BAY PORT LIMIT STATUS OWN ID MODEL SOURCE <<< "$LINE"
    ID=$(trimmed "$ID")
    [ -n "$ID" ] || continue
    EXTRA_DEVICE_IDS+=("$ID")
    EXTRA_DEVICE_NAME[$ID]=$(trimmed "$NAME")
    EXTRA_DEVICE_TYPE[$ID]=$(trimmed "$TYPE")
    EXTRA_DEVICE_GROUP[$ID]=$(trimmed "$GROUP")
    EXTRA_DEVICE_BAY[$ID]=$(trimmed "$BAY")
    EXTRA_DEVICE_PORT[$ID]=$(trimmed "$PORT")
    EXTRA_DEVICE_PUBLISHED_CRITICAL[$ID]=$(trimmed "$LIMIT")
    EXTRA_DEVICE_STATUS[$ID]=$(trimmed "$STATUS")
    EXTRA_DEVICE_MODEL[$ID]=$(trimmed "$MODEL")
    EXTRA_DEVICE_SOURCE[$ID]=$(trimmed "$SOURCE")
    [ -n "${EXTRA_DEVICE_GROUP[$ID]}" ] || EXTRA_DEVICE_GROUP[$ID]=${EXTRA_DEVICE_TYPE[$ID]}
    for WORD in $OWN; do
      case "$WORD" in
        enabled=yes|enabled=no) EXTRA_DEVICE_ENABLED[$ID]=${WORD#*=} ;;
        start=[0-9]*|critical=[0-9]*)
          if [[ "${WORD#*=}" =~ ^[0-9]+$ ]]; then
            if [[ "$WORD" == start=* ]]; then EXTRA_DEVICE_START[$ID]=$((10#${WORD#*=})); else EXTRA_DEVICE_CRITICAL[$ID]=$((10#${WORD#*=})); fi
          else
            FAN_CONFIG_PROBLEMS+="devices.list ${EXTRA_DEVICE_NAME[$ID]}: \"$WORD\" is not a whole °C"$'\n'
          fi
          ;;
        *) FAN_CONFIG_PROBLEMS+="devices.list ${EXTRA_DEVICE_NAME[$ID]}: \"$WORD\" (own settings are enabled=yes|no start=N critical=N)"$'\n' ;;
      esac
    done
  done < "$DEVICES_LIST"
  if [ -r "$FAN_TEST_STATE" ]; then
    while IFS='|' read -r SECTION KEY VALUE NOTE; do
      case "$KEY" in
        enabled) FAN_TEST_ENABLED=$VALUE ;;
        ends) FAN_TEST_ENDS=$VALUE ;;
        # "fan 4" : the number is kept as written, read_fan_test() checks it
        fan\ *) FAN_TEST_FANS[${KEY#fan }]=$VALUE ;;
      esac
    done <<< "$(read_config_lines "$FAN_TEST_STATE")"
  fi
  FAN_CONFIG_LOADED_SIGNATURE=$(fan_config_signature)
}

# One line per setting load_fan_config left out, for the log
function print_fan_config_problems() {
  [ -n "$FAN_CONFIG_PROBLEMS" ] || return 0
  printf '%s' "$FAN_CONFIG_PROBLEMS" | sed 's/^/Extra devices: ignored, /'
}

# The slot server.conf names for a CPU port, or nothing
function slot_of_port() {
  local SLOT
  [ -n "$1" ] || return 0
  for SLOT in "${SERVER_SLOT_NAMES[@]}"; do
    [[ " ${SERVER_SLOT_PORTS[$SLOT]} " == *" $1 "* ]] && { echo "$SLOT"; return 0; }
  done
}

# Where a device is, as people say it : "bay 13", "slot 6", "port 0000:80:03.0" (a slot not named yet)
function device_place() {
  local -r ID="$1"
  local SLOT
  if [ -n "${EXTRA_DEVICE_BAY[$ID]:-}" ]; then echo "bay ${EXTRA_DEVICE_BAY[$ID]}"
  elif SLOT=$(slot_of_port "${EXTRA_DEVICE_PORT[$ID]:-}") && [ -n "$SLOT" ]; then echo "slot $SLOT"
  elif [ -n "${EXTRA_DEVICE_PORT[$ID]:-}" ]; then echo "port ${EXTRA_DEVICE_PORT[$ID]}"
  fi
}

# The group a device's limits come from : its own group, or its type's when that group is gone
function extra_device_limits_group() {
  local GROUP="${EXTRA_DEVICE_GROUP[$1]}"
  [[ " ${EXTRA_GROUP_NAMES[*]} " == *" $GROUP "* ]] || GROUP="${EXTRA_DEVICE_TYPE[$1]}"
  echo "$GROUP"
}

# A device's effective settings, after its group : prints "enabled|start|critical"
function extra_device_settings() {
  local -r ID="$1"
  local GROUP
  GROUP=$(extra_device_limits_group "$ID")
  local ENABLED="${EXTRA_DEVICE_ENABLED[$ID]:-group}"
  [ "$ENABLED" == group ] && ENABLED="${EXTRA_GROUP_ENABLED[$GROUP]:-no}"
  [ "${EXTRA_DEVICE_STATUS[$ID]:-present}" == present ] || ENABLED=no
  echo "$ENABLED|${EXTRA_DEVICE_START[$ID]:-${EXTRA_GROUP_START[$GROUP]:-}}|${EXTRA_DEVICE_CRITICAL[$ID]:-${EXTRA_GROUP_CRITICAL[$GROUP]:-}}"
}

# A type's proposed limits : CRITICAL is the lowest its devices publish, one publishing none counting as
# the type's default. Prints "critical start where-it-came-from"
function extra_device_group_proposed_limits() {
  local -r TYPE="$1"
  local DEFAULT_CRITICAL SPAN
  read -r DEFAULT_CRITICAL SPAN <<< "$(extra_device_group_defaults "$TYPE")"
  local ID PUBLISHED LOWEST="" ORIGIN=""
  for ID in "${EXTRA_DEVICE_IDS[@]}"; do
    [ "${EXTRA_DEVICE_TYPE[$ID]}" == "$TYPE" ] || continue
    [ "${EXTRA_DEVICE_STATUS[$ID]:-present}" == present ] || continue
    PUBLISHED="${EXTRA_DEVICE_PUBLISHED_CRITICAL[$ID]:-}"
    if [ -n "$PUBLISHED" ]; then
      if [ -z "$LOWEST" ] || (( PUBLISHED < LOWEST )); then LOWEST=$PUBLISHED; ORIGIN="published by ${EXTRA_DEVICE_NAME[$ID]}"; fi
    else
      if [ -z "$LOWEST" ] || (( DEFAULT_CRITICAL < LOWEST )); then LOWEST=$DEFAULT_CRITICAL; ORIGIN="default, ${EXTRA_DEVICE_NAME[$ID]} publishes none"; fi
    fi
  done
  [ -n "$LOWEST" ] || { LOWEST=$DEFAULT_CRITICAL; ORIGIN="default"; }
  echo "$LOWEST $((LOWEST - SPAN)) $ORIGIN"
}

# Every type has a group of its own name : one missing gets the proposed limits, disabled
function add_missing_type_groups() {
  local TYPE CRITICAL START ORIGIN
  for TYPE in $EXTRA_DEVICE_TYPES; do
    [[ " ${EXTRA_GROUP_NAMES[*]} " == *" $TYPE "* ]] && continue
    read -r CRITICAL START ORIGIN <<< "$(extra_device_group_proposed_limits "$TYPE")"
    EXTRA_GROUP_NAMES+=("$TYPE")
    EXTRA_GROUP_ENABLED[$TYPE]=no; EXTRA_GROUP_START[$TYPE]=$START; EXTRA_GROUP_CRITICAL[$TYPE]=$CRITICAL
  done
}

# Writes FILE from what is printed, whole or not at all. Usage : { ...; } | write_config_file FILE
function write_config_file() {
  mkdir -p "${1%/*}" || return 1
  cat > "$1.new" && mv "$1.new" "$1"
}

# Prints "key = value  # note" lines with the keys and values in columns. Reads "key|value|note" lines
function print_aligned_lines() {
  local -a KEYS=() VALUES=() NOTES=()
  local KEY VALUE NOTE KEY_WIDTH=0 VALUE_WIDTH=0 I
  while IFS='|' read -r KEY VALUE NOTE; do
    [ -n "$KEY" ] || continue
    KEYS+=("$KEY"); VALUES+=("$VALUE"); NOTES+=("$NOTE")
    (( ${#KEY} > KEY_WIDTH )) && KEY_WIDTH=${#KEY}
    (( ${#VALUE} > VALUE_WIDTH )) && VALUE_WIDTH=${#VALUE}
  done
  for I in "${!KEYS[@]}"; do
    if [ -n "${NOTES[$I]}" ]; then
      printf '%-*s = %-*s  # %s\n' "$KEY_WIDTH" "${KEYS[$I]}" "$VALUE_WIDTH" "${VALUES[$I]}" "${NOTES[$I]}"
    else
      printf '%-*s = %s\n' "$KEY_WIDTH" "${KEYS[$I]}" "${VALUES[$I]}"
    fi
  done
}

# The lines of each section, without its heading : the /config files and saved profiles share them
function print_fan_position_lines() {
  local FAN
  for FAN in $(printf '%s\n' "${!SERVER_FAN_POSITION[@]}" | sort -n); do
    echo "fan $FAN|${SERVER_FAN_POSITION[$FAN]}|"
  done | print_aligned_lines
}

function print_bay_lines() {
  local AREA
  for AREA in "${SERVER_BAY_AREAS[@]}"; do
    echo "$AREA|${SERVER_BAYS[$AREA]}|${SERVER_BAY_NOTE[$AREA]}"
  done | print_aligned_lines
}

function print_slot_lines() {
  local SLOT
  for SLOT in "${SERVER_SLOT_NAMES[@]}"; do
    echo "slot $SLOT|${SERVER_SLOT_PORTS[$SLOT]}|${SERVER_SLOT_NOTE[$SLOT]}"
  done | print_aligned_lines
}

function zone_name_width() {
  local ZONE WIDTH=4
  for ZONE in "${EXTRA_ZONE_NAMES[@]}"; do (( ${#ZONE} > WIDTH )) && WIDTH=${#ZONE}; done
  echo "$WIDTH"
}

function print_zone_place_lines() {
  local ZONE PLACES
  for ZONE in "${EXTRA_ZONE_NAMES[@]}"; do
    PLACES=$(zone_places_text "$ZONE")
    [ -n "$PLACES" ] && echo "$ZONE|$PLACES|${EXTRA_ZONE_NOTE[$ZONE]}"
  done | print_aligned_lines
}

function print_zone_fans_lines() {
  local ZONE VALUE
  for ZONE in "${EXTRA_ZONE_NAMES[@]}"; do
    [ -n "${EXTRA_ZONE_FANS[$ZONE]:-}" ] || continue
    VALUE="fans ${EXTRA_ZONE_FANS[$ZONE]}"
    [ -n "${EXTRA_ZONE_BIAS[$ZONE]:-}" ] && VALUE+=" : bias ${EXTRA_ZONE_BIAS[$ZONE]}"
    echo "$ZONE|$VALUE|${EXTRA_ZONE_FANS_NOTE[$ZONE]}"
  done | print_aligned_lines
}

function print_group_lines() {
  local GROUP VALUE
  for GROUP in "${EXTRA_GROUP_NAMES[@]}"; do
    printf -v VALUE '%-3s %3s %3s' "${EXTRA_GROUP_ENABLED[$GROUP]:-no}" "${EXTRA_GROUP_START[$GROUP]:-}" "${EXTRA_GROUP_CRITICAL[$GROUP]:-}"
    [ -n "${EXTRA_GROUP_MODEL[$GROUP]:-}" ] && VALUE+=" : model ${EXTRA_GROUP_MODEL[$GROUP]}"
    echo "$GROUP|$VALUE|${EXTRA_GROUP_NOTE[$GROUP]}"
  done | print_aligned_lines
}

function write_server_conf() {
  local KEY
  {
    cat <<'HEADER'
# ==================================================================================================
#  The server : where things plug in, and which places share an air lane (zones). Their fans are in
#  fans.conf. Written from a profile (fan-setup load-profile), changed with fan-setup slot and
#  fan-setup zone, or by hand. See it all with : fan-setup show
#  Left and right are as you face the front of the server.
# ==================================================================================================

[server]
HEADER
    for KEY in profile model fans; do
      [ -n "${SERVER_SETTING[$KEY]:-}" ] && printf '%-7s = %s\n' "$KEY" "${SERVER_SETTING[$KEY]}"
    done
    if (( ${#SERVER_FAN_POSITION[@]} > 0 )); then
      printf '\n[fans]       # where each fan sits, numbered as the iDRAC numbers them\n'
      print_fan_position_lines
    fi
    printf '\n[bays]       # drive bays, numbered as the SAS controller reports them\n'
    print_bay_lines
    printf '\n[slots]      # PCIe slots, by the CPU port each one hangs off (fan-setup show slots)\n'
    print_slot_lines
    printf '\n[zones]      # places sharing an air lane : bays, slots, CPUs, or a device by name\n'
    print_zone_place_lines
  } | write_config_file "$SERVER_CONF"
}

function write_groups_conf() {
  {
    cat <<'HEADER'
# ==================================================================================================
#  Groups : how hot each group of devices may get. One line per group :
#
#      name = use start critical [: model <model name, * matches anything>]
#
#  use       yes : the group's devices raise the fans. no : they are only watched
#  start     °C where they start raising the fans (like the CPU curve's start)
#  critical  °C where the fans go to Dell's own profile
#  model     new devices of that model join this group on a rescan
#
#  Every device starts in the group named after its type (hdd, nvme, gpu, other). Change groups with :
#      fan-setup group <name> yes 40 55        fan-setup move <device or bay N> to <group>
# ==================================================================================================

[groups]
HEADER
    print_group_lines
  } | write_config_file "$GROUPS_CONF"
}

function write_fans_conf() {
  {
    cat <<'HEADER'
# ==================================================================================================
#  Fans : which fans each zone of server.conf drives. One line per zone :
#
#      zone = fans <numbers> [: bias <points>]
#
#  The hottest thing in a zone raises only the zone's fans ; anything in no zone raises every fan.
#  bias : extra points on the zone's fans while everything is cool, fading out half way up the curve.
#  Fans are numbered as the iDRAC numbers them. A fan in two zones runs at the faster of the two.
#  Change them with : fan-setup zone <name> fans 1 2      fan-setup zone <name> bias 10
#  Find which fans cool what with : docker exec -d <container> fan-test map
# ==================================================================================================

[zones]
HEADER
    print_zone_fans_lines
  } | write_config_file "$FANS_CONF"
}

# Devices sorted by type, then bay, then name
function sorted_device_ids() {
  local ID TYPE ORDER=0 RANK
  for TYPE in $EXTRA_DEVICE_TYPES; do
    for ID in "${EXTRA_DEVICE_IDS[@]}"; do
      [ "${EXTRA_DEVICE_TYPE[$ID]}" == "$TYPE" ] || continue
      RANK=${EXTRA_DEVICE_BAY[$ID]:-999}
      printf '%d %04d %s\t%s\n' "$ORDER" "$RANK" "${EXTRA_DEVICE_NAME[$ID]}" "$ID"
    done
    ORDER=$((ORDER + 1))
  done | sort | cut -f2
}

function write_devices_list() {
  local ID OWN NAME_WIDTH=4 ID_WIDTH=2 MODEL_WIDTH=5
  for ID in "${EXTRA_DEVICE_IDS[@]}"; do
    (( ${#EXTRA_DEVICE_NAME[$ID]} > NAME_WIDTH )) && NAME_WIDTH=${#EXTRA_DEVICE_NAME[$ID]}
    (( ${#ID} > ID_WIDTH )) && ID_WIDTH=${#ID}
    (( ${#EXTRA_DEVICE_MODEL[$ID]} > MODEL_WIDTH )) && MODEL_WIDTH=${#EXTRA_DEVICE_MODEL[$ID]}
  done
  {
    cat <<'HEADER'
# ==================================================================================================
#  Devices this container found, one per line. Written by fan-setup ; the settings are in groups.conf,
#  server.conf and fans.conf.
#
#  name      what Unraid (or the system) calls it
#  type      hdd, nvme, gpu or other : what the device is
#  group     whose limits it follows (groups.conf). Change it with : fan-setup move <name> to <group>
#  bay       the drive bay its SAS controller reports
#  port      the CPU port a card hangs off : server.conf [slots] names it
#  limit     the critical temperature the device itself publishes, if any
#  status    present, or missing (no longer found : an enabled missing device raises the fans)
#  own       settings for this device alone, instead of its group's : enabled=no start=38 critical=50
#  id, model, source   how the controller finds the device again
#
#  Find new devices, mark removed ones missing :  fan-setup rescan   (your "own" settings are kept)
# ==================================================================================================
HEADER
    printf '# %-*s | %-5s | %-8s | %3s | %-12s | %5s | %-7s | %-16s | %-*s | %-*s | %s\n' \
      "$((NAME_WIDTH - 2))" "name" type group bay port limit status own "$ID_WIDTH" id "$MODEL_WIDTH" model source
    for ID in $(sorted_device_ids); do
      OWN=""
      [ -n "${EXTRA_DEVICE_ENABLED[$ID]:-}" ] && [ "${EXTRA_DEVICE_ENABLED[$ID]}" != group ] && OWN="enabled=${EXTRA_DEVICE_ENABLED[$ID]}"
      [ -n "${EXTRA_DEVICE_START[$ID]:-}" ] && OWN+="${OWN:+ }start=${EXTRA_DEVICE_START[$ID]}"
      [ -n "${EXTRA_DEVICE_CRITICAL[$ID]:-}" ] && OWN+="${OWN:+ }critical=${EXTRA_DEVICE_CRITICAL[$ID]}"
      printf '%-*s | %-5s | %-8s | %3s | %-12s | %5s | %-7s | %-16s | %-*s | %-*s | %s\n' \
        "$NAME_WIDTH" "${EXTRA_DEVICE_NAME[$ID]}" "${EXTRA_DEVICE_TYPE[$ID]}" "${EXTRA_DEVICE_GROUP[$ID]}" \
        "${EXTRA_DEVICE_BAY[$ID]:-}" "${EXTRA_DEVICE_PORT[$ID]:-}" "${EXTRA_DEVICE_PUBLISHED_CRITICAL[$ID]:-}" \
        "${EXTRA_DEVICE_STATUS[$ID]:-present}" "$OWN" "$ID_WIDTH" "$ID" "$MODEL_WIDTH" "${EXTRA_DEVICE_MODEL[$ID]}" \
        "${EXTRA_DEVICE_SOURCE[$ID]}"
    done
  } | write_config_file "$DEVICES_LIST"
}

function write_fan_test_state() {
  local FAN
  {
    cat <<'HEADER'
# A fan test, written by fan-test and read by the controller on its next check. Start and stop one with :
#     docker exec <container> fan-test on fan 4 +20 for 30     (minutes : 30 if left out, 240 at most)
#     docker exec <container> fan-test off
# fan N = +X adds X points to what fan N gets, fan N = X holds it at X%. It ends on its own at "ends"
# (seconds since 1970). A device at its critical temperature or a hot CPU still hands the fans to Dell.
HEADER
    echo "enabled = $FAN_TEST_ENABLED"
    echo "ends    = $FAN_TEST_ENDS"
    for FAN in $(printf '%s\n' "${!FAN_TEST_FANS[@]}" | sort -n); do
      echo "fan $FAN = ${FAN_TEST_FANS[$FAN]}"
    done
  } | write_config_file "$FAN_TEST_STATE"
}

# Writes everything fan-setup changes : the four files that are not the test
function write_fan_config() {
  add_missing_type_groups
  write_server_conf && write_groups_conf && write_fans_conf && write_devices_list
}

# Discovery merged into devices.list : new devices added (in the group whose model they match, or the
# one named after their type), devices no longer found marked missing, everything set by hand kept.
# Prints what changed
function rescan_extra_devices() {
  load_fan_config || true
  local -A FOUND=()
  local ID TYPE NAME MODEL SOURCE CRITICAL START TEMPERATURE BAY PORT GROUP
  while IFS='|' read -r ID TYPE NAME MODEL SOURCE CRITICAL START TEMPERATURE BAY PORT; do
    [ -n "$ID" ] || continue
    FOUND[$ID]=1
    if [ -z "${EXTRA_DEVICE_TYPE[$ID]:-}" ]; then
      EXTRA_DEVICE_IDS+=("$ID")
      EXTRA_DEVICE_TYPE[$ID]=$TYPE
      EXTRA_DEVICE_GROUP[$ID]=$TYPE
      for GROUP in "${EXTRA_GROUP_NAMES[@]}"; do
        # shellcheck disable=SC2053 # the group's model is a pattern
        [ -n "${EXTRA_GROUP_MODEL[$GROUP]:-}" ] && [[ "$MODEL" == ${EXTRA_GROUP_MODEL[$GROUP]} ]] && { EXTRA_DEVICE_GROUP[$ID]=$GROUP; break; }
      done
      echo "added   $ID ($NAME, ${EXTRA_DEVICE_GROUP[$ID]})"
    elif [ "${EXTRA_DEVICE_STATUS[$ID]:-present}" != present ]; then
      echo "back    $ID ($NAME)"
    fi
    EXTRA_DEVICE_NAME[$ID]=$NAME; EXTRA_DEVICE_MODEL[$ID]=$MODEL; EXTRA_DEVICE_SOURCE[$ID]=$SOURCE
    EXTRA_DEVICE_PUBLISHED_CRITICAL[$ID]=$CRITICAL; EXTRA_DEVICE_STATUS[$ID]=present
    # Where it is now : a drive or card moved elsewhere moves to that place's zone
    EXTRA_DEVICE_BAY[$ID]=$BAY
    EXTRA_DEVICE_PORT[$ID]=$PORT
  done <<< "$(discover_extra_devices)"
  for ID in "${EXTRA_DEVICE_IDS[@]}"; do
    if [ -z "${FOUND[$ID]:-}" ] && [ "${EXTRA_DEVICE_STATUS[$ID]:-present}" == present ]; then
      EXTRA_DEVICE_STATUS[$ID]=missing
      echo "missing $ID (${EXTRA_DEVICE_NAME[$ID]})"
    fi
  done
  write_fan_config
}

# The single devices.conf of earlier versions, turned into the five files once : same devices, same
# limits, same zones, so the fans run exactly as before. The old file is kept as devices.conf.converted.
# Prints what it did, nothing when there was nothing to do
function convert_devices_conf() {
  [ -r "$DEVICES_CONF" ] && [ ! -e "$DEVICES_LIST" ] || return 0
  clear_fan_config
  local SECTION KEY VALUE NOTE KIND NAME
  while IFS='|' read -r SECTION KEY VALUE NOTE; do
    KIND=${SECTION%% *}; NAME=$(trimmed "${SECTION#* }")
    [ "$KIND" == group ] && { [[ " ${EXTRA_GROUP_NAMES[*]} " == *" $NAME "* ]] || EXTRA_GROUP_NAMES+=("$NAME"); }
    [ "$KIND" == zone ] && add_zone_name "$NAME"
    case "$KIND:$KEY" in
      group:enabled) EXTRA_GROUP_ENABLED[$NAME]=$VALUE ;;
      group:start) EXTRA_GROUP_START[$NAME]=$VALUE ;;
      group:critical) EXTRA_GROUP_CRITICAL[$NAME]=$VALUE ;;
      device:name) EXTRA_DEVICE_IDS+=("$NAME"); EXTRA_DEVICE_NAME[$NAME]=$VALUE ;;
      device:group) EXTRA_DEVICE_TYPE[$NAME]=$VALUE; EXTRA_DEVICE_GROUP[$NAME]=$VALUE ;;
      device:model) EXTRA_DEVICE_MODEL[$NAME]=$VALUE ;;
      device:source) EXTRA_DEVICE_SOURCE[$NAME]=$VALUE ;;
      device:enabled) [ "$VALUE" == group ] || EXTRA_DEVICE_ENABLED[$NAME]=$VALUE ;;
      device:start) EXTRA_DEVICE_START[$NAME]=$VALUE ;;
      device:critical) EXTRA_DEVICE_CRITICAL[$NAME]=$VALUE ;;
      device:published_critical) EXTRA_DEVICE_PUBLISHED_CRITICAL[$NAME]=$VALUE ;;
      device:status) EXTRA_DEVICE_STATUS[$NAME]=$VALUE ;;
      device:bay) EXTRA_DEVICE_BAY[$NAME]=$VALUE ;;
      zone:fans) EXTRA_ZONE_FANS[$NAME]=$VALUE ;;
      zone:bays) EXTRA_ZONE_BAYS[$NAME]=$VALUE ;;
      zone:devices) EXTRA_ZONE_DEVICES[$NAME]=$VALUE ;;
      zone:cpus) EXTRA_ZONE_CPUS[$NAME]=$VALUE ;;
      zone:bias) EXTRA_ZONE_BIAS[$NAME]=$VALUE ;;
      test:enabled) FAN_TEST_ENABLED=$VALUE ;;
      test:ends) FAN_TEST_ENDS=$VALUE ;;
      test:fan\ *) FAN_TEST_FANS[${KEY#fan }]=$VALUE ;;
    esac
  done <<< "$(read_config_lines "$DEVICES_CONF")"
  # The old file did not record which port a card hangs off : discovery does
  local ID TYPE PORT REST
  while IFS='|' read -r ID TYPE REST; do
    PORT=${REST##*|}
    [ -n "${EXTRA_DEVICE_NAME[$ID]:-}" ] && EXTRA_DEVICE_PORT[$ID]=$PORT
  done <<< "$(discover_extra_devices)"
  write_fan_config && write_fan_test_state && mv "$DEVICES_CONF" "$DEVICES_CONF.converted" || return 1
  echo "Converted $DEVICES_CONF into server.conf, groups.conf, fans.conf, devices.list and test.state (the old file is kept as devices.conf.converted)"
}

# --- the monitoring loop --------------------------------------------------------------------------

# The current temperature of one device : a number, "idle" for a spun-down drive, or nothing
function read_extra_device_temperature() {
  local -r ID="$1"
  local -r SERIAL="${ID#serial:}"
  local CONTROLLER HWMON NAME DISK_ID TEMPERATURE
  case "${EXTRA_DEVICE_SOURCE[$ID]}" in
    hwmon)
      if [[ "$ID" == pci:* ]]; then
        HWMON=$(hwmon_directory_of_device "$EXTRA_DEVICES_SYS_ROOT/bus/pci/devices/${ID#pci:}")
      else
        for CONTROLLER in "$EXTRA_DEVICES_SYS_ROOT"/class/nvme/nvme*; do
          [ "$(read_trimmed "$CONTROLLER/serial")" == "$SERIAL" ] || continue
          HWMON=$(hwmon_directory_of_device "$CONTROLLER/device")
          [ -n "$HWMON" ] || HWMON=$(hwmon_directory_of_device "$CONTROLLER")
          break
        done
      fi
      [ -n "${HWMON:-}" ] && hwmon_hottest_temperature "$HWMON"
      ;;
    unraid)
      local AGE
      AGE=$(unraid_disks_age)
      [ -n "$AGE" ] && (( AGE <= EXTRA_DEVICES_UNRAID_MAX_AGE )) || return 0
      while IFS='|' read -r NAME DISK_ID TEMPERATURE; do
        [[ -n "$DISK_ID" && "$DISK_ID" == *"$SERIAL"* ]] || continue
        if [ "$TEMPERATURE" == "*" ]; then echo idle; elif [[ "$TEMPERATURE" =~ ^[0-9]+$ ]]; then echo "$TEMPERATURE"; fi
        return 0
      done <<< "$(unraid_disks)"
      ;;
  esac
}

EXTRA_DEVICES_HELD_TEMPERATURE=""
EXTRA_DEVICES_LOWER_SINCE=""
EXTRA_DEVICES_MISSING_BOOST=0
EXTRA_DEVICES_DRIVING=""
EXTRA_DEVICES_PREVIOUS_DRIVING=""
EXTRA_DEVICES_PREVIOUS_MISSING=""

# Called once per monitoring cycle : reloads the settings files when one changed, then reads every enabled
# device. Leaves EXTRA_DEVICES_CRITICAL (label/temperature pairs), EXTRA_DEVICES_MISSING (names) and
# EXTRA_DEVICES_HOTTEST_ON_THE_CPU_SCALE (with the name in EXTRA_DEVICES_HOTTEST_NAME) for what drives
# every fan, FAN_ZONE_LIVE (with FAN_ZONE_LIVE_NAME) for what sits in a fan zone
function refresh_extra_devices() {
  EXTRA_DEVICES_TABLE_CELLS=""
  EXTRA_DEVICES_CRITICAL=()
  EXTRA_DEVICES_MISSING=()
  EXTRA_DEVICES_HOTTEST_ON_THE_CPU_SCALE=""
  EXTRA_DEVICES_HOTTEST_NAME=""
  FAN_ZONE_LIVE=()
  FAN_ZONE_LIVE_NAME=()
  is_extra_devices_enabled || return 0
  if [ "$(fan_config_signature)" != "${FAN_CONFIG_LOADED_SIGNATURE:-}" ]; then
    load_fan_config || return 0
    print_fan_config_problems
  fi
  read_fan_test
  resolve_fan_zones
  local ID ENABLED START CRITICAL TEMPERATURE PLACED TYPE ZONE
  local -r CPU_START="$CPU_TEMPERATURE_THRESHOLD_TO_START_LINE_INTERPOLATION" CPU_CRITICAL="$CPU_TEMPERATURE_THRESHOLD"
  local -A TABLE_HOTTEST=() TABLE_HOTTEST_NAME=() TABLE_IDLE=()
  EXTRA_DEVICES_STATUS_ROWS=()
  for ID in "${EXTRA_DEVICE_IDS[@]}"; do
    IFS="|" read -r ENABLED START CRITICAL <<< "$(extra_device_settings "$ID")"
    [ "$ENABLED" == yes ] || [ "${EXTRA_DEVICE_STATUS[$ID]:-present}" == present ] || continue
    TEMPERATURE=$(read_extra_device_temperature "$ID")
    # For STATUS_PAGE : every device this loop looks at, as "name|group|temperature|enabled|start|critical"
    EXTRA_DEVICES_STATUS_ROWS+=("${EXTRA_DEVICE_NAME[$ID]}|${EXTRA_DEVICE_GROUP[$ID]}|$TEMPERATURE|$ENABLED|$START|$CRITICAL")
    # The table shows every present device, enabled or not, one column per type : it is a temperature
    # column like Inlet
    TYPE="${EXTRA_DEVICE_TYPE[$ID]}"
    if [ "$TEMPERATURE" == idle ]; then
      TABLE_IDLE[$TYPE]=1
    elif [ -n "$TEMPERATURE" ] && { [ -z "${TABLE_HOTTEST[$TYPE]:-}" ] || (( TEMPERATURE > TABLE_HOTTEST[$TYPE] )); }; then
      TABLE_HOTTEST[$TYPE]=$TEMPERATURE
      # "i915 (0000:84:00.0)" reads as "i915" : the address is in fan-setup --list
      TABLE_HOTTEST_NAME[$TYPE]="${EXTRA_DEVICE_NAME[$ID]%% (*}"
    fi
    [ "$ENABLED" == yes ] || continue
    if ! [[ "$START" =~ ^[0-9]+$ && "$CRITICAL" =~ ^[0-9]+$ ]] || (( START >= CRITICAL )); then continue; fi
    if [ -z "$TEMPERATURE" ]; then
      EXTRA_DEVICES_MISSING+=("${EXTRA_DEVICE_NAME[$ID]}")
      continue
    fi
    [ "$TEMPERATURE" == idle ] && continue
    if (( TEMPERATURE >= CRITICAL )); then
      EXTRA_DEVICES_CRITICAL+=("${EXTRA_DEVICE_NAME[$ID]}" "$TEMPERATURE")
      continue
    fi
    (( TEMPERATURE > START )) || continue
    PLACED=$(( CPU_START + (CPU_CRITICAL - CPU_START) * (TEMPERATURE - START) / (CRITICAL - START) ))
    # A device in a fan zone drives that zone's fans only
    if [ -n "${EXTRA_DEVICE_ZONES[$ID]:-}" ]; then
      for ZONE in ${EXTRA_DEVICE_ZONES[$ID]}; do
        if [ -z "${FAN_ZONE_LIVE[$ZONE]:-}" ] || (( PLACED > FAN_ZONE_LIVE[$ZONE] )); then
          FAN_ZONE_LIVE[$ZONE]=$PLACED
          FAN_ZONE_LIVE_NAME[$ZONE]="${EXTRA_DEVICE_NAME[$ID]%% (*} ${TEMPERATURE}°C"
        fi
      done
      continue
    fi
    if [ -z "$EXTRA_DEVICES_HOTTEST_ON_THE_CPU_SCALE" ] || (( PLACED > EXTRA_DEVICES_HOTTEST_ON_THE_CPU_SCALE )); then
      EXTRA_DEVICES_HOTTEST_ON_THE_CPU_SCALE=$PLACED
      EXTRA_DEVICES_HOTTEST_NAME="${EXTRA_DEVICE_NAME[$ID]} ${TEMPERATURE}°C"
    fi
  done
  # One cell per column of the heading : the type's hottest device, "spun down" when all of them are,
  # "-" when nothing could be read
  local WIDTH CELL
  EXTRA_DEVICES_TABLE_CELLS=""
  for TYPE in $EXTRA_DEVICES_TABLE_GROUPS; do
    WIDTH=${EXTRA_DEVICES_TABLE_NAME_WIDTH[$TYPE]}
    if [ -n "${TABLE_HOTTEST[$TYPE]:-}" ]; then
      # The number is padded apart from "°C" : "°" is two bytes in the container's POSIX locale
      printf -v CELL '  %*s %3s' "$WIDTH" "${TABLE_HOTTEST_NAME[$TYPE]:0:$WIDTH}" "${TABLE_HOTTEST[$TYPE]}"
      CELL+="°C"
    elif [ -n "${TABLE_IDLE[$TYPE]:-}" ]; then
      printf -v CELL '  %*s' "$((WIDTH + 6))" "spun down"
    else
      printf -v CELL '  %*s' "$((WIDTH + 6))" "-"
    fi
    EXTRA_DEVICES_TABLE_CELLS+="$CELL"
  done
  # The Fans % column reads "-" until apply_per_fan_speeds() fills it : a cycle that hands the fans to
  # Dell never gets that far, and its row must still line up
  EXTRA_DEVICES_TABLE_CELLS_WITHOUT_FANS=$EXTRA_DEVICES_TABLE_CELLS
  if (( EXTRA_DEVICES_NUMBER_OF_FANS > 0 )); then
    printf -v CELL '  %*s' "$FANS_COLUMN_WIDTH" "-"
    EXTRA_DEVICES_TABLE_CELLS+="$CELL"
  fi
}

# The columns the table gains after Exhaust : one per type that has devices, sized once at startup for
# its longest device name. Empty when the feature is off, so the table is then exactly the stock one
EXTRA_DEVICES_TABLE_GROUPS=""
EXTRA_DEVICES_TABLE_HEADING=""
EXTRA_DEVICES_TABLE_CELLS=""
declare -A EXTRA_DEVICES_TABLE_NAME_WIDTH=()
function build_extra_devices_table_heading() {
  local GROUP ID NAME WIDTH HEADING
  EXTRA_DEVICES_TABLE_GROUPS=""
  EXTRA_DEVICES_TABLE_HEADING=""
  for GROUP in $EXTRA_DEVICE_TYPES; do
    WIDTH=0
    for ID in "${EXTRA_DEVICE_IDS[@]}"; do
      [ "${EXTRA_DEVICE_TYPE[$ID]}" == "$GROUP" ] || continue
      NAME="${EXTRA_DEVICE_NAME[$ID]%% (*}"
      (( ${#NAME} > WIDTH )) && WIDTH=${#NAME}
    done
    (( WIDTH > 0 )) || continue
    # Wide enough for "spun down", and never wider than a name worth reading
    (( WIDTH < 3 )) && WIDTH=3
    (( WIDTH > 16 )) && WIDTH=16
    EXTRA_DEVICES_TABLE_NAME_WIDTH[$GROUP]=$WIDTH
    EXTRA_DEVICES_TABLE_GROUPS+="$GROUP "
    printf -v HEADING '  %*s' "$((WIDTH + 6))" "$(extra_device_group_column_title "$GROUP")"
    EXTRA_DEVICES_TABLE_HEADING+="$HEADING"
  done
}

# Like is_any_CPU_overheating(), appending to the same OVERHEATING_CPUS_AND_TEMPERATURES pairs so the
# Comment column names the device the way it names a CPU
function is_any_extra_device_overheating() {
  (( ${#EXTRA_DEVICES_CRITICAL[@]} > 0 )) || return 1
  OVERHEATING_CPUS_AND_TEMPERATURES+=("${EXTRA_DEVICES_CRITICAL[@]}")
}

# The temperature the curve follows : the hottest CPU, unless an enabled device placed on the CPU scale
# is hotter. The device part goes through the hysteresis ; the CPUs never do. With fan zones, only what
# is in no zone counts here, and each zone gets its own temperature and speed (compute_fan_zone_speeds)
# Usage : compute_temperature_for_the_fan_curve $HOTTEST_CPU_TEMPERATURE
function compute_temperature_for_the_fan_curve() {
  local CPU_FOR_EVERY_FAN="$1"
  # shellcheck disable=SC2034 # read by Dell_iDRAC_fan_controller.sh
  TEMPERATURE_FOR_THE_FAN_CURVE="$1"
  EXTRA_DEVICES_DRIVING=""
  FAN_ZONE_SPEED=()
  FAN_ZONES_DRIVING=""
  FAN_ZONES_DRIVING_KEY=""
  FAN_ZONE_HOTTEST_TEMPERATURE=""
  is_extra_devices_enabled || return 0
  if $FAN_ZONES_ACTIVE && (( ${#CPU_ZONES[@]} > 0 )); then
    hottest_cpu_outside_the_fan_zones
    CPU_FOR_EVERY_FAN=$HOTTEST_CPU_OUTSIDE_THE_FAN_ZONES
    TEMPERATURE_FOR_THE_FAN_CURVE=$CPU_FOR_EVERY_FAN
  fi
  local -r LIVE="${EXTRA_DEVICES_HOTTEST_ON_THE_CPU_SCALE:-0}" NOW="$(extra_devices_now)"
  if [ -z "$EXTRA_DEVICES_HELD_TEMPERATURE" ] || (( LIVE >= EXTRA_DEVICES_HELD_TEMPERATURE )); then
    EXTRA_DEVICES_HELD_TEMPERATURE=$LIVE
    EXTRA_DEVICES_LOWER_SINCE=""
    [ -n "$EXTRA_DEVICES_HOTTEST_NAME" ] && EXTRA_DEVICES_HELD_NAME=$EXTRA_DEVICES_HOTTEST_NAME
  elif [ -z "$EXTRA_DEVICES_LOWER_SINCE" ]; then
    EXTRA_DEVICES_LOWER_SINCE=$NOW
  elif (( NOW - EXTRA_DEVICES_LOWER_SINCE >= EXTRA_DEVICES_STEP_DOWN_DELAY )); then
    EXTRA_DEVICES_HELD_TEMPERATURE=$(( EXTRA_DEVICES_HELD_TEMPERATURE - EXTRA_DEVICES_STEP_DOWN_DEGREES ))
    (( EXTRA_DEVICES_HELD_TEMPERATURE < LIVE )) && EXTRA_DEVICES_HELD_TEMPERATURE=$LIVE
    EXTRA_DEVICES_LOWER_SINCE=$NOW
  fi
  # Every CPU in a zone leaves no CPU reading here : a device past its start then drives every fan alone
  if { [[ "$CPU_FOR_EVERY_FAN" =~ ^[0-9]+$ ]] && (( EXTRA_DEVICES_HELD_TEMPERATURE > CPU_FOR_EVERY_FAN )); } || \
    { [ -z "$CPU_FOR_EVERY_FAN" ] && $FAN_ZONES_ACTIVE && (( EXTRA_DEVICES_HELD_TEMPERATURE > 0 )); }; then
    # shellcheck disable=SC2034 # read by Dell_iDRAC_fan_controller.sh
    TEMPERATURE_FOR_THE_FAN_CURVE=$EXTRA_DEVICES_HELD_TEMPERATURE
    EXTRA_DEVICES_DRIVING="${EXTRA_DEVICES_HELD_NAME:-}"
  fi
  $FAN_ZONES_ACTIVE && compute_fan_zone_speeds
  return 0
}

# The fan speed with the missing-device escalation added : +EXTRA_DEVICES_MISSING_DEVICE_STEP per check
# while any enabled device can't be read, up to 100%, back to nothing as soon as all of them read again
# Usage : compute_fan_speed_with_missing_device_escalation $DECIMAL_FAN_SPEED
function compute_fan_speed_with_missing_device_escalation() {
  FAN_SPEED_WITH_ESCALATION="$1"
  if ! is_extra_devices_enabled || (( ${#EXTRA_DEVICES_MISSING[@]} == 0 )); then
    EXTRA_DEVICES_MISSING_BOOST=0
    return 0
  fi
  EXTRA_DEVICES_MISSING_BOOST=$(( EXTRA_DEVICES_MISSING_BOOST + EXTRA_DEVICES_MISSING_DEVICE_STEP ))
  FAN_SPEED_WITH_ESCALATION=$(( $1 + EXTRA_DEVICES_MISSING_BOOST ))
  (( FAN_SPEED_WITH_ESCALATION > 100 )) && FAN_SPEED_WITH_ESCALATION=100
  return 0
}

# The Comment column entry for this cycle's extra device changes, in the controller's own wording, left
# in EXTRA_DEVICES_COMMENT (empty when nothing changed). A global, not an echo : it remembers what it
# last reported, which a $(...) caller would lose
function compute_extra_devices_comment() {
  EXTRA_DEVICES_COMMENT=""
  is_extra_devices_enabled || return 0
  # The controller's own comment wins the column, and it writes one right after this when it takes the
  # fans back from Dell or on its first check : news from here then waits for the next check, not lost
  local CONTROLLER_HAS_NEWS=false
  if [ "${COMMENT:- -}" != " -" ] || ${IS_DELL_DEFAULT_FAN_CONTROL_PROFILE_APPLIED:-false} || ${IS_FIRST_MONITORING_CYCLE:-false}; then
    CONTROLLER_HAS_NEWS=true
  fi
  local MISSING="" NAME
  for NAME in "${EXTRA_DEVICES_MISSING[@]}"; do MISSING+="${MISSING:+, }$NAME"; done
  local COMMENT=""
  if [ "$MISSING" != "$EXTRA_DEVICES_PREVIOUS_MISSING" ]; then
    if [ -n "$MISSING" ]; then
      COMMENT="$MISSING temperature could not be read, fan speed raised by ${EXTRA_DEVICES_MISSING_DEVICE_STEP}% per check until it can."
    else
      COMMENT="All device temperatures can be read again."
    fi
  else
    # Compared by name only ("flex1 46°C" as "flex1") : a degree up or down is not news
    if [ "${EXTRA_DEVICES_DRIVING% *}" != "${EXTRA_DEVICES_PREVIOUS_DRIVING% *}" ]; then
      if [ -n "$EXTRA_DEVICES_DRIVING" ]; then
        COMMENT="$EXTRA_DEVICES_DRIVING is the hottest relative to its limits, it drives the fan curve."
      else
        COMMENT="The CPUs drive the fan curve again."
      fi
    fi
    if [ "$FAN_ZONES_DRIVING_KEY" != "$FAN_ZONES_PREVIOUS_DRIVING" ]; then
      if [ -n "$FAN_ZONES_DRIVING" ]; then
        COMMENT+="${COMMENT:+ }$FAN_ZONES_DRIVING."
      else
        COMMENT+="${COMMENT:+ }No zone is above the curve, every fan follows it."
      fi
    fi
    if [ "$FAN_ZONE_PROBLEMS_TEXT" != "$FAN_ZONE_PREVIOUS_PROBLEMS_TEXT" ] && [ -n "$FAN_ZONE_PROBLEMS_TEXT" ]; then
      COMMENT+="${COMMENT:+ }Fan zones: $FAN_ZONE_PROBLEMS_TEXT."
    fi
  fi
  if [ -z "$COMMENT" ] && ! $FAN_TEST_ACTIVE && $FAN_SPEED_BIAS_ENABLED && [ "$EXTRA_DEVICES_FAN_SPEEDS" != "$EXTRA_DEVICES_PREVIOUS_FAN_SPEEDS" ]; then
    COMMENT="Fans biased to ${EXTRA_DEVICES_FAN_SPEEDS// //}%."
  fi
  $CONTROLLER_HAS_NEWS || EXTRA_DEVICES_PREVIOUS_FAN_SPEEDS=$EXTRA_DEVICES_FAN_SPEEDS
  # A test is named on every check it runs, so nobody reads the log without seeing it
  if $FAN_TEST_ACTIVE && $FAN_TEST_EASED; then
    COMMENT="Test on, $FAN_TEST_MINUTES_LEFT min left, but past half way up the curve so no fan goes below it: $FAN_TEST_TEXT.${COMMENT:+ $COMMENT}"
  elif $FAN_TEST_ACTIVE; then
    COMMENT="Test on, $FAN_TEST_MINUTES_LEFT min left: $FAN_TEST_TEXT.${COMMENT:+ $COMMENT}"
  elif $FAN_TEST_JUST_ENDED; then
    COMMENT="Test over, back to normal.${COMMENT:+ $COMMENT}"
  fi
  if ! $CONTROLLER_HAS_NEWS; then
    EXTRA_DEVICES_PREVIOUS_MISSING=$MISSING
    EXTRA_DEVICES_PREVIOUS_DRIVING=$EXTRA_DEVICES_DRIVING
    FAN_ZONES_PREVIOUS_DRIVING=$FAN_ZONES_DRIVING_KEY
    FAN_ZONE_PREVIOUS_PROBLEMS_TEXT=$FAN_ZONE_PROBLEMS_TEXT
  fi
  # shellcheck disable=SC2034 # read by Dell_iDRAC_fan_controller.sh
  EXTRA_DEVICES_COMMENT=$COMMENT
}

# The startup lines : the first start finds the devices, every start says which groups drive the fans
function start_extra_devices() {
  if ! is_extra_devices_enabled; then
    echo "Extra devices: Disabled"
    [[ "${FAN_SPEED_BIAS:-0}" == "0" ]] || echo "Fan speed bias: Ignored, it needs EXTRA_DEVICES=true"
    return 0
  fi
  # What /sys and Unraid describe is the machine this container runs on : only worth anything when that
  # is the server being cooled, which the controller already knows how to prove (issue #465)
  if $NETWORK_MODE && ! is_this_container_running_on_the_controlled_server; then
    EXTRA_DEVICES=false
    echo "Extra devices: Disabled, this container could not be shown to run on the server it cools ($SAME_MACHINE_VERDICT_REASON)"
    [[ "${FAN_SPEED_BIAS:-0}" == "0" ]] || echo "Fan speed bias: Ignored, it needs extra devices"
    return 0
  fi
  convert_devices_conf | sed 's/^/Extra devices: /'
  if [ ! -r "$DEVICES_LIST" ]; then
    echo "Extra devices: first start, discovering devices into $FAN_CONFIG_DIRECTORY"
    rescan_extra_devices | sed 's/^/  /'
  fi
  if ! load_fan_config; then
    echo "Extra devices: Enabled, but $DEVICES_LIST could not be read or written ; only the CPUs drive the fans"
    return 0
  fi
  build_extra_devices_table_heading
  echo "Extra devices: Enabled ($FAN_CONFIG_DIRECTORY)"
  print_fan_config_problems
  # One line per group that drives the fans, and one per device with settings of its own
  local ID GROUP ENABLED START CRITICAL MEMBERS COUNT=0
  for GROUP in "${EXTRA_GROUP_NAMES[@]}"; do
    MEMBERS=""
    for ID in "${EXTRA_DEVICE_IDS[@]}"; do
      [ "$(extra_device_limits_group "$ID")" == "$GROUP" ] || continue
      [ -z "${EXTRA_DEVICE_ENABLED[$ID]:-}${EXTRA_DEVICE_START[$ID]:-}${EXTRA_DEVICE_CRITICAL[$ID]:-}" ] || continue
      IFS="|" read -r ENABLED START CRITICAL <<< "$(extra_device_settings "$ID")"
      [ "$ENABLED" == yes ] && MEMBERS+="${MEMBERS:+ }${EXTRA_DEVICE_NAME[$ID]%% (*}"
    done
    [ -n "$MEMBERS" ] || continue
    echo "  $GROUP: start ${EXTRA_GROUP_START[$GROUP]}°C, critical ${EXTRA_GROUP_CRITICAL[$GROUP]}°C: $MEMBERS"
    COUNT=$((COUNT + 1))
  done
  for ID in "${EXTRA_DEVICE_IDS[@]}"; do
    [ -n "${EXTRA_DEVICE_ENABLED[$ID]:-}${EXTRA_DEVICE_START[$ID]:-}${EXTRA_DEVICE_CRITICAL[$ID]:-}" ] || continue
    IFS="|" read -r ENABLED START CRITICAL <<< "$(extra_device_settings "$ID")"
    [ "$ENABLED" == yes ] || continue
    echo "  ${EXTRA_DEVICE_NAME[$ID]} (own settings): start ${START}°C, critical ${CRITICAL}°C"
    COUNT=$((COUNT + 1))
  done
  (( COUNT > 0 )) || echo "  none enabled yet : run \"fan-setup\" in the container, or edit $GROUPS_CONF"
  if ! $LINE_INTERPOLATION_ENABLED; then
    echo "  Note: HIGH_FAN_SPEED is not set, so devices can only hand the fans to Dell at their critical temperature"
  fi
  count_the_fans
  start_fan_speed_bias
  start_fan_zones
}

# --- fan speed bias -------------------------------------------------------------------------------
# Runs the fans at one end of the chassis faster than the rest, at low speeds only, for hardware the CPUs
# do not cover (a rear drive cage, say). Three settings, all optional but the first :
#   FAN_SPEED_BIAS        percentage points the edge fan gets on top of the curve, 0 to 30. Empty or 0 : off
#   FAN_SPEED_BIAS_SIDE   left (the fan 1 end, the default) or right (the end with the highest fan number)
#   FAN_SPEED_BIAS_SPLIT  share of the fans that get a bias, in percent, 50 by default
# The biased fans ramp from half the bias next to the unbiased ones up to the whole bias at the edge, so 6
# fans, 20, left, 50 give +20 +15 +10 +0 +0 +0. Full at FAN_SPEED, fading to nothing half way up to
# HIGH_FAN_SPEED, so a hot server always runs every fan at one speed, as Dell's own profile does. Only with
# EXTRA_DEVICES=true
FAN_SPEED_BIAS="${FAN_SPEED_BIAS:-}"
FAN_SPEED_BIAS_SIDE="${FAN_SPEED_BIAS_SIDE:-left}"
FAN_SPEED_BIAS_SPLIT="${FAN_SPEED_BIAS_SPLIT:-50}"
FAN_SPEED_BIAS_ENABLED=false
FAN_SPEED_BIAS_POINTS=()
# The highest bias a fan may get. More than this between neighbours makes the slower fan's air loop back
readonly MAXIMUM_FAN_SPEED_BIAS=30

# The bias each fan gets, in fan order, for a number of fans : sets FAN_SPEED_BIAS_POINTS
function compute_fan_speed_bias_points() {
  local -r NUMBER_OF_FANS="$1" BIAS="$2" SIDE="$3" SPLIT="$4"
  # Rounded to the nearest fan, and never none
  local BIASED=$(( (NUMBER_OF_FANS * SPLIT + 50) / 100 ))
  (( BIASED < 1 )) && BIASED=1
  local I FROM_THE_EDGE POINTS
  FAN_SPEED_BIAS_POINTS=()
  for (( I = 0; I < NUMBER_OF_FANS; I++ )); do
    FROM_THE_EDGE=$I
    [ "$SIDE" == "right" ] && FROM_THE_EDGE=$(( NUMBER_OF_FANS - 1 - I ))
    POINTS=0
    if (( FROM_THE_EDGE < BIASED )); then
      POINTS=$BIAS
      # Half the bias on the innermost biased fan, rounded to the nearest point
      (( BIASED > 1 )) && POINTS=$(( BIAS - (BIAS * FROM_THE_EDGE + BIASED - 1) / (2 * (BIASED - 1)) ))
    fi
    FAN_SPEED_BIAS_POINTS+=("$POINTS")
  done
}

function start_fan_speed_bias() {
  FAN_SPEED_BIAS_ENABLED=false
  [ -n "$FAN_SPEED_BIAS" ] && [ "$FAN_SPEED_BIAS" != "0" ] || return 0
  if ! [[ "$FAN_SPEED_BIAS" =~ ^[0-9]+$ ]] || (( 10#$FAN_SPEED_BIAS > MAXIMUM_FAN_SPEED_BIAS )); then
    print_configuration_error_and_exit "FAN_SPEED_BIAS" "$FAN_SPEED_BIAS" "a whole number of percentage points from 0 to $MAXIMUM_FAN_SPEED_BIAS, e.g. 20"
  fi
  if [ "$FAN_SPEED_BIAS_SIDE" != "left" ] && [ "$FAN_SPEED_BIAS_SIDE" != "right" ]; then
    print_configuration_error_and_exit "FAN_SPEED_BIAS_SIDE" "$FAN_SPEED_BIAS_SIDE" "left (the fan 1 end) or right"
  fi
  if ! [[ "$FAN_SPEED_BIAS_SPLIT" =~ ^[0-9]+$ ]] || (( 10#$FAN_SPEED_BIAS_SPLIT < 1 || 10#$FAN_SPEED_BIAS_SPLIT > 100 )); then
    print_configuration_error_and_exit "FAN_SPEED_BIAS_SPLIT" "$FAN_SPEED_BIAS_SPLIT" "the share of the fans that get a bias, in percent, from 1 to 100, e.g. 50"
  fi
  local -r NUMBER_OF_FANS="$EXTRA_DEVICES_NUMBER_OF_FANS"
  if (( NUMBER_OF_FANS == 0 )); then
    echo "Fan speed bias: Ignored, the iDRAC reports $EXTRA_DEVICES_FAN_RPM_SENSORS fan RPM sensors, it needs 2 to 16"
    return 0
  fi
  compute_fan_speed_bias_points "$NUMBER_OF_FANS" "$((10#$FAN_SPEED_BIAS))" "$FAN_SPEED_BIAS_SIDE" "$((10#$FAN_SPEED_BIAS_SPLIT))"
  FAN_SPEED_BIAS_ENABLED=true
  local FADE_OUT="not fading out (HIGH_FAN_SPEED is not set)"
  if $LINE_INTERPOLATION_ENABLED; then
    FADE_OUT="fading out to none at $(( (DECIMAL_FAN_SPEED + DECIMAL_HIGH_FAN_SPEED) / 2 ))%"
  fi
  local LIST="" I
  for I in "${!FAN_SPEED_BIAS_POINTS[@]}"; do LIST+="${LIST:+ }+${FAN_SPEED_BIAS_POINTS[$I]}"; done
  echo "Fan speed bias: Enabled ($FAN_SPEED_BIAS_SIDE side, $NUMBER_OF_FANS fans $LIST at ${DECIMAL_FAN_SPEED}%, $FADE_OUT)"
}

# One fan running at SPEED with POINTS of bias : the whole bias at FAN_SPEED, none from half way up to
# HIGH_FAN_SPEED, in between in proportion. Sets FADED_FAN_SPEED
function fade_fan_speed_bias() {
  local -r SPEED="$1" POINTS="$2"
  local -r LOW="$DECIMAL_FAN_SPEED"
  # Twice the midpoint, so that the arithmetic below stays in whole numbers
  local TWICE_MIDDLE=$(( 2 * SPEED ))
  $LINE_INTERPOLATION_ENABLED && TWICE_MIDDLE=$(( DECIMAL_FAN_SPEED + DECIMAL_HIGH_FAN_SPEED ))
  local FAN
  if ! $LINE_INTERPOLATION_ENABLED || (( SPEED <= LOW )); then
    FAN=$(( SPEED + POINTS ))
  elif (( 2 * SPEED >= TWICE_MIDDLE )); then
    FAN=$SPEED
  else
    # Rounded to the nearest point
    FAN=$(( SPEED + (2 * POINTS * (TWICE_MIDDLE - 2 * SPEED) + (TWICE_MIDDLE - 2 * LOW)) / (2 * (TWICE_MIDDLE - 2 * LOW)) ))
  fi
  (( FAN > 100 )) && FAN=100
  FADED_FAN_SPEED=$FAN
}

# --- fan test -------------------------------------------------------------------------------------
# A short manual test on top of everything above : single fans nudged ("fan 4 = +20") or held ("fan 4 =
# 70") until a time limit, then back to normal on its own. Kept in test.state, so it
# is set while the controller runs and read on its next check :
#
#   docker exec <container> fan-test on fan 4 +20 for 30     docker exec <container> fan-test off
#
# Safety is unchanged : a device at its critical temperature or a hot CPU hands the fans to Dell, test
# or not, and the test only ever rides on a user profile that was actually applied. Past half way up the
# curve (half way from start to critical, for a CPU or a device) a test can no longer hold a fan below
# what the curve gives it : the fans ramp up as they would without a test
readonly FAN_TEST_DEFAULT_MINUTES=30
# shellcheck disable=SC2034 # read by fan-setup.sh
readonly FAN_TEST_MAXIMUM_MINUTES=240
FAN_TEST_ENABLED=no
FAN_TEST_ENDS=""
declare -A FAN_TEST_FANS=()
FAN_TEST_ACTIVE=false
FAN_TEST_EASED=false
FAN_TEST_JUST_ENDED=false
FAN_TEST_TEXT=""
FAN_TEST_MINUTES_LEFT=0
# One entry per fan, in fan order : "+20", "-10", "70" or nothing
FAN_TEST_CHANGES=()

# A test value is "+N" or "-N" (points added to what the fan would get) or "N" (the fan held at N%)
function is_a_fan_test_value() {
  [[ "$1" =~ ^[+-]?[0-9]+$ ]] && (( 10#${1#[+-]} <= 100 ))
}

# "fan 4 +20, fan 3 70%" : what a test changes, as the log and fan-test say it
function describe_fan_test() {
  local FAN TEXT=""
  for FAN in $(printf '%s\n' "${!FAN_TEST_FANS[@]}" | sort -n); do
    TEXT+="${TEXT:+, }fan $FAN ${FAN_TEST_FANS[$FAN]}"
    [[ "${FAN_TEST_FANS[$FAN]}" == [+-]* ]] || TEXT+="%"
  done
  echo "$TEXT"
}

# Called each check, after the settings are loaded : sets FAN_TEST_ACTIVE, FAN_TEST_CHANGES, FAN_TEST_TEXT
# and FAN_TEST_MINUTES_LEFT. A test past its end is switched off in test.state, so a restart does not
# bring it back ; one switched on by hand without an end gets the default length
function read_fan_test() {
  local -r WAS_ACTIVE=$FAN_TEST_ACTIVE
  FAN_TEST_ACTIVE=false
  FAN_TEST_JUST_ENDED=false
  FAN_TEST_CHANGES=()
  FAN_TEST_TEXT=""
  [ "$FAN_TEST_ENABLED" == yes ] || { $WAS_ACTIVE && FAN_TEST_JUST_ENDED=true; return 0; }
  local NOW
  NOW=$(extra_devices_now)
  if ! [[ "$FAN_TEST_ENDS" =~ ^[0-9]+$ ]]; then
    FAN_TEST_ENDS=$(( NOW + FAN_TEST_DEFAULT_MINUTES * 60 ))
    write_fan_test_state
  fi
  if (( NOW >= FAN_TEST_ENDS )); then
    FAN_TEST_ENABLED=no
    write_fan_test_state
    $WAS_ACTIVE && FAN_TEST_JUST_ENDED=true
    return 0
  fi
  if (( EXTRA_DEVICES_NUMBER_OF_FANS == 0 )); then
    FAN_TEST_TEXT="ignored, the iDRAC reports no fan this container can set on its own"
    FAN_TEST_ACTIVE=true
    FAN_TEST_MINUTES_LEFT=$(( (FAN_TEST_ENDS - NOW + 59) / 60 ))
    return 0
  fi
  local FAN VALUE IGNORED=""
  for (( FAN = 1; FAN <= EXTRA_DEVICES_NUMBER_OF_FANS; FAN++ )); do FAN_TEST_CHANGES+=(""); done
  for FAN in "${!FAN_TEST_FANS[@]}"; do
    VALUE=${FAN_TEST_FANS[$FAN]}
    if [[ "${FAN// /}" =~ ^[0-9]+$ ]] && (( 10#${FAN// /} >= 1 && 10#${FAN// /} <= EXTRA_DEVICES_NUMBER_OF_FANS )) && is_a_fan_test_value "$VALUE"; then
      FAN_TEST_CHANGES[10#${FAN// /} - 1]=$VALUE
    else
      IGNORED+="${IGNORED:+, }fan $FAN = $VALUE"
    fi
  done
  FAN_TEST_TEXT=$(describe_fan_test)
  [ -n "$IGNORED" ] && FAN_TEST_TEXT+=" (ignored: $IGNORED)"
  FAN_TEST_MINUTES_LEFT=$(( (FAN_TEST_ENDS - NOW + 59) / 60 ))
  FAN_TEST_ACTIVE=true
}

# --- fan zones ------------------------------------------------------------------------------------
# Where a part sits decides which fans cool it. A zone is a place, in server.conf, and its fans, in
# fans.conf :
#
#   server.conf  [zones]  rear-left = bays 12 13, slot 6, cpu 1, cache
#                         drives by bay, cards by slot (the CPU port in [slots]), CPUs by number,
#                         anything else by its name in devices.list
#   fans.conf    [zones]  rear-left = fans 1 2 : bias 10
#                         the fans, numbered as the iDRAC lists them, and optionally points these fans
#                         get at low speed, as FAN_SPEED_BIAS, instead of it
#
# Each zone's hottest member is placed on the curve the same way as any device (its group's start and
# critical) and asks for that speed on the zone's fans. Every fan runs at the highest of the curve and of
# its zones. Whatever is in no zone, CPUs included, drives every fan, as without zones. Unchanged : a
# device at its critical temperature or a hot CPU hands every fan to Dell, a missing device raises every
# fan, and no fan runs more than MAXIMUM_FAN_SPEED_GAP points below the fastest. If the iDRAC refuses a
# single-fan command, zones switch off and every member drives every fan again
readonly MAXIMUM_FAN_SPEED_GAP=30
FAN_ZONES_ACTIVE=false
FAN_ZONES_DRIVING=""
FAN_ZONES_DRIVING_KEY=""
FAN_ZONES_PREVIOUS_DRIVING=""
FAN_ZONE_PROBLEMS_TEXT=""
FAN_ZONE_PREVIOUS_PROBLEMS_TEXT=""
FAN_ZONE_HOTTEST_TEMPERATURE=""
HOTTEST_CPU_OUTSIDE_THE_FAN_ZONES=""
declare -a EXTRA_ZONE_NAMES=() FAN_ZONE_STATUS_ROWS=()
declare -A EXTRA_DEVICE_ZONES=() CPU_ZONES=() FAN_ZONE_FANS_OF=() FAN_ZONE_BIAS=() FAN_ZONE_SPEED=() \
  FAN_ZONE_LIVE=() FAN_ZONE_LIVE_NAME=() FAN_ZONE_HELD=() FAN_ZONE_HELD_NAME=() FAN_ZONE_LOWER_SINCE=()

# "1 2", "1,2", "3-5" or a mix : prints the numbers one per line, and "bad:<word>" for a word that is not
# a number or a range
function zone_numbers() {
  local WORD FROM TO N
  for WORD in ${1//,/ }; do
    if [[ "$WORD" =~ ^[0-9]+$ ]]; then
      echo "$((10#$WORD))"
    elif [[ "$WORD" =~ ^([0-9]+)-([0-9]+)$ ]] && (( 10#${BASH_REMATCH[1]} <= 10#${BASH_REMATCH[2]} )); then
      FROM=$((10#${BASH_REMATCH[1]})); TO=$((10#${BASH_REMATCH[2]}))
      for (( N = FROM; N <= TO; N++ )); do echo "$N"; done
    else
      echo "bad:$WORD"
    fi
  done
}

# Why zones can't work on this server right now, or nothing when they can
function why_fan_zones_are_off() {
  if (( EXTRA_DEVICES_NUMBER_OF_FANS == 0 )); then
    echo "the iDRAC reports $EXTRA_DEVICES_FAN_RPM_SENSORS fan RPM sensors, zones need 2 to 16"
  elif $PER_FAN_SPEEDS_REFUSED; then
    echo "the iDRAC refused to set a single fan"
  elif ! $LINE_INTERPOLATION_ENABLED; then
    echo "they need a fan curve, and HIGH_FAN_SPEED is not set"
  fi
}

# Called each check, after the settings are loaded : turns the zones into FAN_ZONE_FANS_OF and
# FAN_ZONE_BIAS (per zone), EXTRA_DEVICE_ZONES (per device id) and CPU_ZONES (per CPU number), and sets
# FAN_ZONES_ACTIVE. What is wrong in a zone is left out of it and listed in FAN_ZONE_PROBLEMS_TEXT
function resolve_fan_zones() {
  FAN_ZONES_ACTIVE=false
  FAN_ZONE_FANS_OF=()
  FAN_ZONE_BIAS=()
  EXTRA_DEVICE_ZONES=()
  CPU_ZONES=()
  FAN_ZONE_PROBLEMS_TEXT=""
  (( ${#EXTRA_ZONE_NAMES[@]} > 0 )) || return 0
  [ -z "$(why_fan_zones_are_off)" ] || return 0
  local ZONE N FANS BAYS PORTS SLOT ID NAME WORD PROBLEMS=""
  # Before the first check the CPUs are not counted yet : any CPU number is taken then
  local -r CPU_COUNT=${#DETECTED_CPU_TEMPERATURES[@]}
  for ZONE in "${EXTRA_ZONE_NAMES[@]}"; do
    FANS=""
    for N in $(zone_numbers "${EXTRA_ZONE_FANS[$ZONE]:-}"); do
      if [[ "$N" =~ ^[0-9]+$ ]] && (( N >= 1 && N <= EXTRA_DEVICES_NUMBER_OF_FANS )); then
        [[ " $FANS " == *" $N "* ]] || FANS+="${FANS:+ }$N"
      else
        PROBLEMS+="${PROBLEMS:+, }$ZONE has no fan ${N#bad:}"
      fi
    done
    if [ -z "$FANS" ]; then
      if [ -z "${EXTRA_ZONE_FANS[$ZONE]:-}" ]; then
        PROBLEMS+="${PROBLEMS:+, }$ZONE has no fans in fans.conf, its members drive every fan"
      else
        PROBLEMS+="${PROBLEMS:+, }$ZONE has no fans this server has, its members drive every fan"
      fi
      continue
    fi
    FAN_ZONE_FANS_OF[$ZONE]=$FANS
    # load_fan_config() has checked the bias
    [ -n "${EXTRA_ZONE_BIAS[$ZONE]:-}" ] && FAN_ZONE_BIAS[$ZONE]=$((10#${EXTRA_ZONE_BIAS[$ZONE]}))
    BAYS=" $(zone_numbers "${EXTRA_ZONE_BAYS[$ZONE]:-}" | tr '\n' ' ') "
    PORTS=" "
    for SLOT in ${EXTRA_ZONE_SLOTS[$ZONE]:-}; do
      if [ -n "${SERVER_SLOT_PORTS[$SLOT]:-}" ]; then
        PORTS+="${SERVER_SLOT_PORTS[$SLOT]} "
      else
        PROBLEMS+="${PROBLEMS:+, }$ZONE names slot $SLOT, which server.conf [slots] does not"
      fi
    done
    for ID in "${EXTRA_DEVICE_IDS[@]}"; do
      NAME="${EXTRA_DEVICE_NAME[$ID]%% (*}"
      if [[ " ${EXTRA_ZONE_DEVICES[$ZONE]:-} " == *" $NAME "* || " ${EXTRA_ZONE_DEVICES[$ZONE]:-} " == *" $ID "* ]] || \
        { [ -n "${EXTRA_DEVICE_BAY[$ID]:-}" ] && [[ "$BAYS" == *" ${EXTRA_DEVICE_BAY[$ID]} "* ]]; } || \
        { [ -n "${EXTRA_DEVICE_PORT[$ID]:-}" ] && [[ "$PORTS" == *" ${EXTRA_DEVICE_PORT[$ID]} "* ]]; }; then
        EXTRA_DEVICE_ZONES[$ID]+="${EXTRA_DEVICE_ZONES[$ID]:+ }$ZONE"
      fi
    done
    for N in $(zone_numbers "${EXTRA_ZONE_CPUS[$ZONE]:-}"); do
      if [[ "$N" =~ ^[0-9]+$ ]] && (( N >= 1 )) && { (( CPU_COUNT == 0 )) || (( N <= CPU_COUNT )); }; then
        CPU_ZONES[$N]+="${CPU_ZONES[$N]:+ }$ZONE"
      else
        PROBLEMS+="${PROBLEMS:+, }$ZONE has no CPU ${N#bad:}"
      fi
    done
    for WORD in ${EXTRA_ZONE_DEVICES[$ZONE]:-}; do
      for ID in "${EXTRA_DEVICE_IDS[@]}"; do
        [[ "$WORD" == "${EXTRA_DEVICE_NAME[$ID]%% (*}" || "$WORD" == "$ID" ]] && continue 2
      done
      PROBLEMS+="${PROBLEMS:+, }$ZONE names no device $WORD"
    done
    FAN_ZONES_ACTIVE=true
  done
  FAN_ZONE_PROBLEMS_TEXT=$PROBLEMS
}

# The hottest CPU in no zone, in HOTTEST_CPU_OUTSIDE_THE_FAN_ZONES : nothing when every CPU is in one
function hottest_cpu_outside_the_fan_zones() {
  HOTTEST_CPU_OUTSIDE_THE_FAN_ZONES=""
  local I TEMPERATURE
  for I in "${!DETECTED_CPU_TEMPERATURES[@]}"; do
    [ -z "${CPU_ZONES[$((I + 1))]:-}" ] || continue
    TEMPERATURE=${DETECTED_CPU_TEMPERATURES[$I]}
    is_temperature_reading_valid "$TEMPERATURE" || continue
    TEMPERATURE=$(normalize_decimal_value "$TEMPERATURE")
    if [ -z "$HOTTEST_CPU_OUTSIDE_THE_FAN_ZONES" ] || (( TEMPERATURE > HOTTEST_CPU_OUTSIDE_THE_FAN_ZONES )); then
      HOTTEST_CPU_OUTSIDE_THE_FAN_ZONES=$TEMPERATURE
    fi
  done
}

# Each zone's temperature (its hottest device through the same hysteresis as the rest, or its hottest
# CPU) and the speed the curve gives it, in FAN_ZONE_SPEED. FAN_ZONES_DRIVING names the zones asking for
# more than the curve gives every fan, for the log
function compute_fan_zone_speeds() {
  local EVERY_FAN
  EVERY_FAN=$(compute_interpolated_fan_speed "$TEMPERATURE_FOR_THE_FAN_CURVE")
  local -r NOW="$(extra_devices_now)"
  local ZONE LIVE TEMPERATURE NAME N CPU SPEED DRIVING="" DRIVING_KEY=""
  FAN_ZONE_STATUS_ROWS=()
  for ZONE in "${EXTRA_ZONE_NAMES[@]}"; do
    [ -n "${FAN_ZONE_FANS_OF[$ZONE]:-}" ] || continue
    # The same hysteresis as the devices that drive every fan : up at once, down in steps
    LIVE=${FAN_ZONE_LIVE[$ZONE]:-0}
    if [ -z "${FAN_ZONE_HELD[$ZONE]:-}" ] || (( LIVE >= FAN_ZONE_HELD[$ZONE] )); then
      FAN_ZONE_HELD[$ZONE]=$LIVE
      FAN_ZONE_LOWER_SINCE[$ZONE]=""
      [ -n "${FAN_ZONE_LIVE_NAME[$ZONE]:-}" ] && FAN_ZONE_HELD_NAME[$ZONE]=${FAN_ZONE_LIVE_NAME[$ZONE]}
    elif [ -z "${FAN_ZONE_LOWER_SINCE[$ZONE]:-}" ]; then
      FAN_ZONE_LOWER_SINCE[$ZONE]=$NOW
    elif (( NOW - FAN_ZONE_LOWER_SINCE[$ZONE] >= EXTRA_DEVICES_STEP_DOWN_DELAY )); then
      FAN_ZONE_HELD[$ZONE]=$(( FAN_ZONE_HELD[$ZONE] - EXTRA_DEVICES_STEP_DOWN_DEGREES ))
      (( FAN_ZONE_HELD[$ZONE] < LIVE )) && FAN_ZONE_HELD[$ZONE]=$LIVE
      FAN_ZONE_LOWER_SINCE[$ZONE]=$NOW
    fi
    TEMPERATURE=${FAN_ZONE_HELD[$ZONE]}
    NAME=""
    (( TEMPERATURE > 0 )) && NAME=${FAN_ZONE_HELD_NAME[$ZONE]:-}
    # The zone's CPUs, never held back
    for N in "${!CPU_ZONES[@]}"; do
      [[ " ${CPU_ZONES[$N]} " == *" $ZONE "* ]] || continue
      CPU=${DETECTED_CPU_TEMPERATURES[$((N - 1))]:-}
      is_temperature_reading_valid "$CPU" || continue
      CPU=$(normalize_decimal_value "$CPU")
      if (( CPU > TEMPERATURE )); then TEMPERATURE=$CPU; NAME="CPU $N ${CPU}°C"; fi
    done
    (( TEMPERATURE > 0 )) || continue
    SPEED=$(compute_interpolated_fan_speed "$TEMPERATURE")
    FAN_ZONE_SPEED[$ZONE]=$SPEED
    if [ -z "$FAN_ZONE_HOTTEST_TEMPERATURE" ] || (( TEMPERATURE > FAN_ZONE_HOTTEST_TEMPERATURE )); then
      FAN_ZONE_HOTTEST_TEMPERATURE=$TEMPERATURE
    fi
    FAN_ZONE_STATUS_ROWS+=("$ZONE|${FAN_ZONE_FANS_OF[$ZONE]}|$NAME|$SPEED")
    if [[ "$EVERY_FAN" =~ ^[0-9]+$ ]] && (( SPEED > EVERY_FAN )); then
      DRIVING+="${DRIVING:+, }$NAME drives $ZONE (fans ${FAN_ZONE_FANS_OF[$ZONE]})"
      # The same without the temperature : what the log compares, so a degree up or down is no news
      DRIVING_KEY+="${DRIVING_KEY:+, }${NAME% *} drives $ZONE"
    fi
  done
  FAN_ZONES_DRIVING=$DRIVING
  FAN_ZONES_DRIVING_KEY=$DRIVING_KEY
}

# The startup lines : each zone, its fans and what is in it
function start_fan_zones() {
  resolve_fan_zones
  (( ${#EXTRA_ZONE_NAMES[@]} > 0 )) || return 0
  local -r WHY="$(why_fan_zones_are_off)"
  if [ -n "$WHY" ]; then
    echo "Fan zones: Ignored, $WHY ; every device drives every fan"
    return 0
  fi
  echo "Fan zones: Enabled"
  local ZONE ID MEMBERS N PLACE
  for ZONE in "${EXTRA_ZONE_NAMES[@]}"; do
    [ -n "${FAN_ZONE_FANS_OF[$ZONE]:-}" ] || continue
    MEMBERS=""
    for ID in "${EXTRA_DEVICE_IDS[@]}"; do
      [[ " ${EXTRA_DEVICE_ZONES[$ID]:-} " == *" $ZONE "* ]] || continue
      MEMBERS+="${MEMBERS:+, }${EXTRA_DEVICE_NAME[$ID]%% (*}"
      PLACE=$(device_place "$ID")
      [ -n "$PLACE" ] && MEMBERS+=" ($PLACE)"
    done
    for N in "${!CPU_ZONES[@]}"; do
      [[ " ${CPU_ZONES[$N]} " == *" $ZONE "* ]] && MEMBERS+="${MEMBERS:+, }CPU $N"
    done
    echo "  $ZONE: fans ${FAN_ZONE_FANS_OF[$ZONE]}${FAN_ZONE_BIAS[$ZONE]:+, bias +${FAN_ZONE_BIAS[$ZONE]}}: ${MEMBERS:-nothing found in it}"
  done
  [ -n "$FAN_ZONE_PROBLEMS_TEXT" ] && echo "  Ignored: $FAN_ZONE_PROBLEMS_TEXT"
  return 0
}

# --- per-fan speeds -------------------------------------------------------------------------------
# The zones, the bias and the test all set fans one by one, after the user profile set every fan at once. Fans are
# numbered by the iDRAC from 1, and fan N answers to identifier N - 1
EXTRA_DEVICES_NUMBER_OF_FANS=0
EXTRA_DEVICES_FAN_RPM_SENSORS=0
EXTRA_DEVICES_FAN_SPEEDS=""
EXTRA_DEVICES_PREVIOUS_FAN_SPEEDS=""
FANS_COLUMN_WIDTH=0
PER_FAN_SPEEDS_REFUSED=false

# The fans are counted once, from the iDRAC's RPM sensors : a server does not grow fans while the
# container runs. 0 when there are fewer than 2 or more than 16, and then no fan is set on its own
function count_the_fans() {
  EXTRA_DEVICES_FAN_RPM_SENSORS=$(ipmitool -I $IDRAC_LOGIN_STRING sdr type fan 2>/dev/null | grep -c 'RPM')
  EXTRA_DEVICES_NUMBER_OF_FANS=0
  (( EXTRA_DEVICES_FAN_RPM_SENSORS >= 2 && EXTRA_DEVICES_FAN_RPM_SENSORS <= 16 )) || return 0
  EXTRA_DEVICES_NUMBER_OF_FANS=$EXTRA_DEVICES_FAN_RPM_SENSORS
  # "100/100/100/100/100/100" is the widest the column can get
  FANS_COLUMN_WIDTH=$(( EXTRA_DEVICES_NUMBER_OF_FANS * 4 - 1 ))
  local HEADING
  printf -v HEADING '  %*s' "$FANS_COLUMN_WIDTH" "Fans %"
  EXTRA_DEVICES_TABLE_HEADING+="$HEADING"
}

# Every fan's speed for a curve speed, as "50 45 40 50 30 30" in EXTRA_DEVICES_FAN_SPEEDS : the zones
# first (each fan at the highest of the curve and its zones), then the bias (a zone's own, or else
# FAN_SPEED_BIAS), then the gap limit, then the test
function compute_per_fan_speeds() {
  local -r SPEED="$1"
  local -a SPEEDS=() POINTS=()
  local I CHANGE ZONE FAN ZONE_SPEED
  for (( I = 0; I < EXTRA_DEVICES_NUMBER_OF_FANS; I++ )); do SPEEDS+=("$SPEED"); POINTS+=(0); done
  $FAN_SPEED_BIAS_ENABLED && POINTS=("${FAN_SPEED_BIAS_POINTS[@]}")
  if $FAN_ZONES_ACTIVE; then
    local -A ZONE_BIASED=()
    for ZONE in "${!FAN_ZONE_FANS_OF[@]}"; do
      ZONE_SPEED=${FAN_ZONE_SPEED[$ZONE]:-}
      # A missing device raises every fan, zones included
      if [ -n "$ZONE_SPEED" ]; then
        ZONE_SPEED=$(( ZONE_SPEED + EXTRA_DEVICES_MISSING_BOOST ))
        (( ZONE_SPEED > 100 )) && ZONE_SPEED=100
      fi
      for FAN in ${FAN_ZONE_FANS_OF[$ZONE]}; do
        I=$(( FAN - 1 ))
        [ -n "$ZONE_SPEED" ] && (( ZONE_SPEED > SPEEDS[I] )) && SPEEDS[I]=$ZONE_SPEED
        [ -n "${FAN_ZONE_BIAS[$ZONE]:-}" ] || continue
        # A zone's bias replaces FAN_SPEED_BIAS on its fans ; two zones sharing a fan, the larger wins
        if [ -z "${ZONE_BIASED[$I]:-}" ] || (( FAN_ZONE_BIAS[$ZONE] > POINTS[I] )); then POINTS[I]=${FAN_ZONE_BIAS[$ZONE]}; fi
        ZONE_BIASED[$I]=1
      done
    done
  fi
  local TOP=0
  for I in "${!SPEEDS[@]}"; do
    fade_fan_speed_bias "${SPEEDS[$I]}" "${POINTS[$I]}"
    SPEEDS[I]=$FADED_FAN_SPEED
    (( SPEEDS[I] > TOP )) && TOP=${SPEEDS[$I]}
  done
  # No fan far below the fastest : the slow one's air would loop back
  for I in "${!SPEEDS[@]}"; do
    (( SPEEDS[I] < TOP - MAXIMUM_FAN_SPEED_GAP )) && SPEEDS[I]=$(( TOP - MAXIMUM_FAN_SPEED_GAP ))
  done
  FAN_TEST_EASED=false
  if $FAN_TEST_ACTIVE; then
    local -a CURVE=("${SPEEDS[@]}")
    # Half way up the curve, for what drives every fan or for any zone : the test may still raise a fan,
    # no longer hold one below the curve
    local HOTTEST="${TEMPERATURE_FOR_THE_FAN_CURVE:-}"
    [[ "$FAN_ZONE_HOTTEST_TEMPERATURE" =~ ^[0-9]+$ ]] && { ! [[ "$HOTTEST" =~ ^[0-9]+$ ]] || (( FAN_ZONE_HOTTEST_TEMPERATURE > HOTTEST )); } && HOTTEST=$FAN_ZONE_HOTTEST_TEMPERATURE
    if $LINE_INTERPOLATION_ENABLED && [[ "$HOTTEST" =~ ^[0-9]+$ ]] && \
      (( 2 * HOTTEST >= CPU_TEMPERATURE_THRESHOLD_TO_START_LINE_INTERPOLATION + CPU_TEMPERATURE_THRESHOLD )); then
      FAN_TEST_EASED=true
    fi
    for I in "${!FAN_TEST_CHANGES[@]}"; do
      CHANGE=${FAN_TEST_CHANGES[$I]}
      [ -n "$CHANGE" ] || continue
      case "$CHANGE" in
        +*) SPEEDS[I]=$(( SPEEDS[I] + 10#${CHANGE#+} )) ;;
        -*) SPEEDS[I]=$(( SPEEDS[I] - 10#${CHANGE#-} )) ;;
        *) SPEEDS[I]=$(( 10#$CHANGE )) ;;
      esac
      (( SPEEDS[I] > 100 )) && SPEEDS[I]=100
      (( SPEEDS[I] < 0 )) && SPEEDS[I]=0
      $FAN_TEST_EASED && (( SPEEDS[I] < CURVE[I] )) && SPEEDS[I]=${CURVE[$I]}
    done
  fi
  EXTRA_DEVICES_FAN_SPEEDS="${SPEEDS[*]}"
}

# Called right after the user profile was applied at SPEED to every fan : sets the fans the zones, the
# bias or the test give another speed, one by one. The table's last column and the comment say what each fan got
function apply_per_fan_speeds() {
  EXTRA_DEVICES_FAN_SPEEDS=""
  (( EXTRA_DEVICES_NUMBER_OF_FANS > 0 )) || return 0
  local -r SPEED="$1"
  compute_per_fan_speeds "$SPEED"
  local CELL
  printf -v CELL '  %*s' "$FANS_COLUMN_WIDTH" "${EXTRA_DEVICES_FAN_SPEEDS// //}"
  EXTRA_DEVICES_TABLE_CELLS="${EXTRA_DEVICES_TABLE_CELLS_WITHOUT_FANS}${CELL}"
  # Only on top of a profile that was actually applied : not in monitoring only mode, not over Dell's
  [[ "$CURRENT_FAN_CONTROL_PROFILE" == User* && "$CURRENT_FAN_CONTROL_PROFILE" != *"not applied"* ]] || return 0
  $PER_FAN_SPEEDS_REFUSED && return 0
  local -a FANS
  read -r -a FANS <<< "$EXTRA_DEVICES_FAN_SPEEDS"
  local I FAN_IDENTIFIER FAN_HEXADECIMAL_SPEED STDERR
  for I in "${!FANS[@]}"; do
    (( FANS[I] == SPEED )) && continue
    # One substitution per statement : see issue #188 in functions.sh's set_log_timestamp()
    printf -v FAN_IDENTIFIER '0x%02x' "$I"
    printf -v FAN_HEXADECIMAL_SPEED '0x%02x' "${FANS[$I]}"
    STDERR=$(ipmitool -I $IDRAC_LOGIN_STRING raw 0x30 0x30 0x02 "$FAN_IDENTIFIER" "$FAN_HEXADECIMAL_SPEED" 2>&1 >/dev/null)
    # shellcheck disable=SC2181  # $? here is the command substitution above
    if [ $? -ne 0 ]; then
      # Refused once, refused for good : every fan stays at the curve speed, as without zones, a bias or a
      # test, and from the next check every zone member drives every fan
      PER_FAN_SPEEDS_REFUSED=true
      print_error "Fan $((I + 1)) could not be set on its own, fan zones, fan speed bias and fan tests switched off, every fan follows the curve. ipmitool said: $STDERR"
      return 1
    fi
  done
}

# --- status page ----------------------------------------------------------------------------------
# STATUS_PAGE : a file this container rewrites every check with the same information as the log, as a
# web page that reloads itself. The container serves nothing : map the file's folder into a web server
# you already run (SWAG, nginx...). Empty : no page. Only with EXTRA_DEVICES=true
STATUS_PAGE="${STATUS_PAGE:-}"
STATUS_PAGE_ROWS=()
readonly STATUS_PAGE_HISTORY=20
EXTRA_DEVICES_STATUS_ROWS=()

# Usage : html_escape VARIABLE "text" : sets VARIABLE to the text, safe to put in the page. No command
# substitution, so the page's many cells never put two in one statement (see issue #188, functions.sh)
function html_escape() {
  local TEXT="$2"
  # The replacements are quoted : bash 5.2 reads a bare "&" in one as the matched text
  TEXT=${TEXT//&/"&amp;"}
  TEXT=${TEXT//</"&lt;"}
  TEXT=${TEXT//>/"&gt;"}
  TEXT=${TEXT//\"/"&quot;"}
  printf -v "$1" '%s' "$TEXT"
}

# Usage : write_status_page "$INLET" "$CPUS (; separated)" "$EXHAUST" "$FAN_CONTROL_PROFILE" "$COMMENT"
function write_status_page() {
  [ -n "$STATUS_PAGE" ] && is_extra_devices_enabled || return 0
  local INLET PROFILE COMMENT EXHAUST
  html_escape INLET "$1"
  html_escape EXHAUST "$3"
  html_escape PROFILE "$4"
  html_escape COMMENT "${5# }"
  local -r CPUS="$2"
  local NOW TIME INTERVAL
  printf -v NOW '%(%s)T' -1
  printf -v TIME '%(%Y-%m-%d %H:%M:%S)T' -1
  INTERVAL=$(convert_duration_to_seconds "${CHECK_INTERVAL:-30}" 2>/dev/null)
  [[ "$INTERVAL" =~ ^[0-9]+$ ]] && (( INTERVAL > 0 )) || INTERVAL=30
  local CPU CPU_CELLS="" CPU_LIST="" I=1
  for CPU in ${CPUS//;/ }; do
    html_escape CPU "$CPU"
    CPU_CELLS+="<div class=card><span>CPU $I</span><b>$CPU°C</b></div>"
    CPU_LIST+="${CPU_LIST:+ / }$CPU"
    I=$((I + 1))
  done
  local FANS_TEXT="every fan the same"
  [ -n "$EXTRA_DEVICES_FAN_SPEEDS" ] && FANS_TEXT="${EXTRA_DEVICES_FAN_SPEEDS// //}%"
  local TEST_BANNER=""
  if $FAN_TEST_ACTIVE; then
    html_escape TEST_BANNER "Test on, $FAN_TEST_MINUTES_LEFT min left: $FAN_TEST_TEXT. It ends on its own, or now with: fan-test off"
    TEST_BANNER="<div id=\"test\">$TEST_BANNER</div>"
  fi
  local DRIVING
  html_escape DRIVING "${EXTRA_DEVICES_HOTTEST_NAME:-the CPUs}"
  # The newest row first, the oldest dropped past STATUS_PAGE_HISTORY
  local ROW
  ROW="<tr><td>$TIME</td><td>$INLET</td><td>$CPU_LIST</td><td>$EXHAUST</td><td>$PROFILE</td><td>$FANS_TEXT</td><td>$COMMENT</td></tr>"
  STATUS_PAGE_ROWS=("$ROW" "${STATUS_PAGE_ROWS[@]:0:$((STATUS_PAGE_HISTORY - 1))}")
  local RECENT_ROWS=""
  for ROW in "${STATUS_PAGE_ROWS[@]}"; do RECENT_ROWS+="$ROW"$'\n'; done
  local DEVICE_ROWS="" NAME GROUP TEMPERATURE ENABLED START CRITICAL STATE
  for ROW in "${EXTRA_DEVICES_STATUS_ROWS[@]}"; do
    IFS='|' read -r NAME GROUP TEMPERATURE ENABLED START CRITICAL <<< "$ROW"
    html_escape NAME "$NAME"
    html_escape START "$START"
    html_escape CRITICAL "$CRITICAL"
    STATE="ok"
    if [ "$TEMPERATURE" == idle ]; then STATE="spun down"; TEMPERATURE="-"
    elif ! [[ "$TEMPERATURE" =~ ^[0-9]+$ ]]; then STATE="not read"; TEMPERATURE="-"
    elif [ "$ENABLED" != yes ]; then STATE="watched only"
    elif [[ "$CRITICAL" =~ ^[0-9]+$ ]] && (( TEMPERATURE >= CRITICAL )); then STATE="critical"
    elif [[ "$START" =~ ^[0-9]+$ ]] && (( TEMPERATURE > START )); then STATE="raising fans"
    fi
    case "$GROUP" in hdd) GROUP=HDD ;; nvme) GROUP=NVMe ;; gpu) GROUP=GPU ;; other) GROUP=Other ;; *) html_escape GROUP "$GROUP" ;; esac
    DEVICE_ROWS+="<tr class=\"${STATE// /-}\"><td>$NAME</td><td>$GROUP</td><td>$TEMPERATURE</td><td>$START</td><td>$CRITICAL</td><td>$STATE</td></tr>"$'\n'
  done
  local ZONE_TABLE="" ZONE FANS SPEED
  if (( ${#FAN_ZONE_STATUS_ROWS[@]} > 0 )); then
    for ROW in "${FAN_ZONE_STATUS_ROWS[@]}"; do
      IFS='|' read -r ZONE FANS NAME SPEED <<< "$ROW"
      html_escape ZONE "$ZONE"
      html_escape NAME "${NAME:--}"
      ZONE_TABLE+="<tr><td>$ZONE</td><td>$FANS</td><td>$NAME</td><td>$SPEED%</td></tr>"$'\n'
    done
    ZONE_TABLE="<h2>Fan zones</h2><div class=\"wrap\"><table><tr><th>Zone</th><th>Fans</th><th>Hottest</th><th>Asks for</th></tr>"$'\n'"$ZONE_TABLE</table></div>"
  fi
  local -r TEMPORARY="$STATUS_PAGE.tmp"
  cat > "$TEMPORARY" 2>/dev/null <<HTML || { print_error "Could not write STATUS_PAGE $STATUS_PAGE"; STATUS_PAGE=""; return 1; }
<!doctype html>
<html lang="en"><head><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1">
<meta http-equiv="refresh" content="$INTERVAL"><title>Fan controller</title>
<style>
:root{--bg:#f6f7f9;--fg:#1d232b;--muted:#5f6b7a;--card:#fff;--line:#dde2e8;--warn:#b26a00;--bad:#c62828;--good:#2e7d32}
@media (prefers-color-scheme:dark){:root{--bg:#14181d;--fg:#e6e9ed;--muted:#9aa5b1;--card:#1d232b;--line:#2c343e;--warn:#f0a43a;--bad:#ef5350;--good:#66bb6a}}
body{margin:0;padding:16px;background:var(--bg);color:var(--fg);font:14px/1.4 system-ui,sans-serif}
h1{font-size:20px;margin:0 0 4px}h2{font-size:15px;margin:20px 0 8px}.muted{color:var(--muted)}
.cards{display:flex;flex-wrap:wrap;gap:8px}.card{background:var(--card);border:1px solid var(--line);border-radius:8px;padding:8px 12px;min-width:110px}
.card span{display:block;color:var(--muted);font-size:12px}.card b{font-size:18px;font-variant-numeric:tabular-nums}
.wrap{overflow-x:auto}table{border-collapse:collapse;background:var(--card);border:1px solid var(--line);border-radius:8px;width:100%}
th,td{padding:5px 10px;border-bottom:1px solid var(--line);text-align:left;white-space:nowrap;font-variant-numeric:tabular-nums}th{color:var(--muted);font-weight:600}
tr.raising-fans td:last-child{color:var(--warn)}tr.critical td:last-child,tr.not-read td:last-child{color:var(--bad);font-weight:600}tr.ok td:last-child{color:var(--good)}
#test{background:var(--warn);color:#fff;padding:8px 12px;border-radius:8px;margin-bottom:12px;font-weight:600}
#stale{display:none;background:var(--bad);color:#fff;padding:8px 12px;border-radius:8px;margin-bottom:12px}
</style></head><body>
<div id="stale">This page has not been updated for a while: is the fan controller still running?</div>
$TEST_BANNER
<h1>Fan controller</h1><div class="muted">Updated $TIME, every ${INTERVAL}s</div>
<h2>Now</h2><div class="cards">
<div class=card><span>Fan profile</span><b>$PROFILE</b></div>
<div class=card><span>Fans</span><b>$FANS_TEXT</b></div>
<div class=card><span>Driving the fans</span><b>$DRIVING</b></div>
<div class=card><span>Inlet</span><b>$INLET°C</b></div>
$CPU_CELLS<div class=card><span>Exhaust</span><b>$EXHAUST°C</b></div>
</div>
<h2>Devices</h2><div class="wrap"><table><tr><th>Device</th><th>Group</th><th>°C</th><th>Start</th><th>Critical</th><th>State</th></tr>
$DEVICE_ROWS</table></div>
$ZONE_TABLE
<h2>Recent checks</h2><div class="wrap"><table><tr><th>Time</th><th>Inlet</th><th>CPUs</th><th>Exhaust</th><th>Profile</th><th>Fans</th><th>Comment</th></tr>
$RECENT_ROWS</table></div>
<script>if(Date.now()/1000-$NOW>3*$INTERVAL+30)document.getElementById("stale").style.display="block"</script>
</body></html>
HTML
  mv -f "$TEMPORARY" "$STATUS_PAGE" 2>/dev/null || { print_error "Could not write STATUS_PAGE $STATUS_PAGE"; STATUS_PAGE=""; return 1; }
}
