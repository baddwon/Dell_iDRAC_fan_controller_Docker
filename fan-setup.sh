#!/bin/bash

# SPDX-FileCopyrightText: 2020-2026 Tigerblue77 and the Dell iDRAC fan controller Docker image contributors
# SPDX-License-Identifier: AGPL-3.0-only

# fan-setup : finds the devices whose temperature this container can read, and keeps the settings files
# in the config folder (/config) : server.conf, groups.conf, fans.conf and devices.list. Run it inside
# the container ("--" in front of a command is optional) :
#
#   docker exec -it <container> fan-setup                  find devices, offer a profile, y/n per group
#   docker exec <container> fan-setup show [what]          the setup as tables : groups, devices, zones,
#                                                          fans or slots (all of them when left out)
#   docker exec <container> fan-setup move <device|bay N> [...] to <group>
#   docker exec <container> fan-setup group <name> yes 40 55 [model <pattern>]  | group <name> no | delete
#   docker exec <container> fan-setup zone <name> add|remove <places>  | fans <N...> | bias <points> | delete
#   docker exec <container> fan-setup slot <name> <port|device> [...]  | slot <name> delete
#   docker exec <container> fan-setup forget <device>      drop a device marked missing
#   docker exec <container> fan-setup rescan               only find new or removed devices
#   docker exec <container> fan-setup list                 what is found right now, change nothing
#   docker exec <container> fan-setup check [fans]         check the setup line by line [and single fans]
#   docker exec <container> fan-setup profiles             the server profiles there are
#   docker exec <container> fan-setup load-profile <name>  copy a profile into the config files
#   docker exec <container> fan-setup save-profile <name>  save this setup as a profile
#   docker exec <container> fan-setup ai-prompt            a prompt for an AI assistant to write a profile
#   docker exec <container> fan-test on fan 4 +20 for 30   nudge or hold single fans for a while
#   docker exec <container> fan-test off | fan-test        end the test now | show it
#   docker exec -d <container> fan-test map                find which fans cool which device (hours)
#
# "fan-test" is this same script under another name (a link in the image), the same as "fan-setup test".
# The running controller picks up any change to the files on its next check.

APP_DIRECTORY="$(readlink -f "${BASH_SOURCE[0]}")"
APP_DIRECTORY="${APP_DIRECTORY%/*}"
[ -r "$APP_DIRECTORY/extra_devices.sh" ] || APP_DIRECTORY=/app
# shellcheck source=extra_devices.sh
source "$APP_DIRECTORY/extra_devices.sh"

# The devices found, one per line. "--without-ids" leaves out the ID column, which holds serial numbers
function print_discovered_devices() {
  local ID_COLUMN="%-34s "
  [ "${1:-}" == "--without-ids" ] && ID_COLUMN="%.0s"
  local -r FORMAT="  $ID_COLUMN%-5s %-22s %-24s %5s %9s %3s %s\n"
  # shellcheck disable=SC2059 # the format is built above
  printf "$FORMAT" "ID" "TYPE" "NAME" "MODEL" "NOW" "PUBLISHED" "BAY" "PORT"
  local ID TYPE NAME MODEL SOURCE CRITICAL START TEMPERATURE BAY PORT
  while IFS='|' read -r ID TYPE NAME MODEL SOURCE CRITICAL START TEMPERATURE BAY PORT; do
    [ -n "$ID" ] || continue
    [[ "$TEMPERATURE" =~ ^[0-9]+$ ]] && TEMPERATURE="${TEMPERATURE}°C"
    # shellcheck disable=SC2059
    printf "$FORMAT" "$ID" "$TYPE" "${NAME:0:22}" "${MODEL:0:24}" "${TEMPERATURE:--}" "${CRITICAL:+${CRITICAL}°C}" "${BAY:--}" "${PORT:--}"
  done <<< "$(discover_extra_devices)"
}

# Loads the config files (converting an old devices.conf first), with every type group there : what
# each command below starts from
function load_setup() {
  convert_devices_conf
  if ! load_fan_config; then
    echo "No $DEVICES_LIST yet : run fan-setup first"
    return 1
  fi
  add_missing_type_groups
}

function this_server_model() {
  read_trimmed "$EXTRA_DEVICES_SYS_ROOT/class/dmi/id/product_name"
}

# "0000:80:03.0" : a PCIe port as server.conf [slots] and devices.list write it
function is_a_pci_port() {
  [[ "$1" =~ ^[0-9a-f]{4}:[0-9a-f]{2}:[0-9a-f]{2}\.[0-7]$ ]]
}

# --- server profiles ------------------------------------------------------------------------------
# A profile is a server's tested setup in files anyone can share. It never holds a serial number or
# anything else that belongs to one machine. The shipped ones come in two layers :
#
#   profiles/<vendor>/<model>/base.conf       what every server of that model shares : [server], [fans]
#                                             (where each fan sits), [slots] (the CPU port of each slot)
#   profiles/<vendor>/<model>/<layout>.conf   one build of it : [bays], [zones], [zone fans], [groups],
#                                             [settings]. "base = <model>" in its [server] reads
#                                             profiles/<vendor>/<model>/base.conf first
#
# A saved profile ("fan-setup save-profile <name>") is one file in /config/profiles with every section.
# Both have a [tested] section saying who tested what. Only fan-setup reads profiles : loading one copies
# it into server.conf, groups.conf and fans.conf, and the controller reads those. See PROFILE-GUIDE.md
PROFILES_SHIPPED="${PROFILES_SHIPPED:-$APP_DIRECTORY/profiles}"
PROFILES_SAVED="${PROFILES_SAVED:-$FAN_CONFIG_DIRECTORY/profiles}"
# The container settings a profile may carry : the curve and the bias, nothing about the iDRAC or the host
readonly PROFILE_SETTINGS="FAN_SPEED HIGH_FAN_SPEED CPU_TEMPERATURE_THRESHOLD_TO_START_LINE_INTERPOLATION CPU_TEMPERATURE_THRESHOLD FAN_SPEED_BIAS FAN_SPEED_BIAS_SIDE FAN_SPEED_BIAS_SPLIT"

# Every profile file, saved ones first, without the bases
function profile_files() {
  local FILE
  for FILE in "$PROFILES_SAVED"/*.conf; do
    [ -f "$FILE" ] && echo "$FILE"
  done
  [ -d "$PROFILES_SHIPPED" ] && find "$PROFILES_SHIPPED" -name '*.conf' ! -name base.conf | sort
  return 0
}

# A profile's name : "dell/r730xd/12lff-flexbay" for a shipped one, the file name for a saved one
function profile_name() {
  local NAME="${1%.conf}"
  NAME=${NAME#"$PROFILES_SHIPPED/"}
  echo "${NAME#"$PROFILES_SAVED/"}"
}

# The file a profile name or path stands for : a file, a saved name, a shipped name, or the last part
# of a shipped name when only one has it ("12lff-flexbay")
function find_profile() {
  local -r NAME="$1"
  local CANDIDATE
  [ -n "$NAME" ] || return 1
  for CANDIDATE in "$NAME" "$PROFILES_SAVED/$NAME.conf" "$PROFILES_SHIPPED/$NAME.conf"; do
    [ -f "$CANDIDATE" ] && { echo "$CANDIDATE"; return 0; }
  done
  local -a MATCHES=()
  mapfile -t MATCHES < <(profile_files | grep "/$NAME\.conf$")
  (( ${#MATCHES[@]} == 1 )) && { echo "${MATCHES[0]}"; return 0; }
  return 1
}

# The base file a layout names in "base = <model>", or nothing
function profile_base_file() {
  local BASE
  BASE=$(read_config_lines "$1" | awk -F'|' '$1 == "server" && $2 == "base" { print $3 }')
  [ -n "$BASE" ] && echo "${1%/*/*}/$BASE/base.conf"
}

# Prints "section|key|value|note" for a profile, its base first
function read_profile() {
  local BASE
  BASE=$(profile_base_file "$1")
  [ -n "$BASE" ] && [ -r "$BASE" ] && read_config_lines "$BASE"
  read_config_lines "$1"
}

# One value of a profile, the last one given. Usage : profile_value FILE SECTION KEY
function profile_value() {
  read_profile "$1" | awk -F'|' -v S="$2" -v K="$3" '$1 == S && $2 == K { V = $3 } END { print V }'
}

# The [tested] lines of one profile file, each led by LABEL. Usage : print_tested LABEL FILE
function print_tested() {
  local -r LABEL="$1"
  local SECTION KEY VALUE NOTE
  while IFS='|' read -r SECTION KEY VALUE NOTE; do
    [ "$SECTION" == tested ] && [ -n "$VALUE" ] && echo "  ${LABEL:+$LABEL }$KEY: $VALUE"
  done <<< "$(read_config_lines "$2")"
  return 0
}

function list_profiles() {
  local FILE NAME MODEL LAYOUT FOUND=false
  while IFS= read -r FILE; do
    [ -n "$FILE" ] || continue
    NAME=$(profile_name "$FILE")
    MODEL=$(profile_value "$FILE" server model)
    LAYOUT=$(profile_value "$FILE" server layout)
    printf "  %-32s %s%s\n" "$NAME" "$MODEL" "${LAYOUT:+, $LAYOUT}"
    FOUND=true
  done <<< "$(profile_files)"
  $FOUND || echo "  No profiles yet. Save yours with: fan-setup save-profile <name>"
}

# The profiles made on MODEL with FANS fans (or not saying how many), one name per line
function matching_profiles() {
  local -r MODEL="$1" FANS="$2"
  [ -n "$MODEL" ] || return 0
  local FILE PROFILE_MODEL PROFILE_FANS
  while IFS= read -r FILE; do
    [ -n "$FILE" ] || continue
    PROFILE_MODEL=$(profile_value "$FILE" server model)
    PROFILE_FANS=$(profile_value "$FILE" server fans)
    [ "${PROFILE_MODEL,,}" == "${MODEL,,}" ] || continue
    [ -z "$PROFILE_FANS" ] || [ "$FANS" == 0 ] || [ "$PROFILE_FANS" == "$FANS" ] || continue
    profile_name "$FILE"
  done <<< "$(profile_files)"
}

function save_profile() {
  local -r NAME="$1"
  if ! [[ "$NAME" =~ ^[A-Za-z0-9._-]+$ ]]; then
    echo "A profile name is letters, digits, dots, dashes and underscores, e.g. r730xd-12lff-flexbay"
    return 2
  fi
  load_setup || return 1
  mkdir -p "$PROFILES_SAVED" || return 1
  local -r FILE="$PROFILES_SAVED/$NAME.conf"
  local KEY FAN FANS="${SERVER_SETTING[fans]:-}"
  [ -n "$FANS" ] || FANS=$(count_idrac_fans)
  {
    echo "# Fan profile $NAME, saved $(date '+%Y-%m-%d') with fan-setup save-profile. Left and right are as"
    echo "# you face the front of the server. Fill in the blanks so others can tell whether it fits their"
    echo "# server. See PROFILE-GUIDE.md"
    echo ""
    echo "[server]"
    echo "vendor = $(read_trimmed "$EXTRA_DEVICES_SYS_ROOT/class/dmi/id/sys_vendor")"
    echo "model  = $(this_server_model)"
    echo "fans   = $FANS"
    echo "layout =            # e.g. 12 x 3.5\" front, 2 x 2.5\" rear flex bay"
    echo ""
    echo "[fans]              # where each fan sits"
    if (( ${#SERVER_FAN_POSITION[@]} > 0 )); then
      print_fan_position_lines
    else
      for (( FAN = 1; FAN <= FANS; FAN++ )); do echo "fan $FAN ="; done
    fi
    echo ""
    echo "[bays]"
    print_bay_lines
    echo ""
    echo "[slots]"
    print_slot_lines
    echo ""
    echo "[zones]             # device names are this server's own : bays, slots and CPUs fit any server like it"
    print_zone_place_lines
    echo ""
    echo "[zone fans]"
    print_zone_fans_lines
    echo ""
    echo "[groups]"
    print_group_lines
    echo ""
    echo "[settings]"
    for KEY in $PROFILE_SETTINGS; do
      [ -n "${!KEY:-}" ] && printf "%-53s = %s\n" "$KEY" "${!KEY}"
    done
    echo ""
    echo "[tested]"
    echo "by    =             # who tested it : a GitHub name, or leave it empty"
    echo "notes =             # what you tested, e.g. which fans cool which area (fan-test map)"
  } > "$FILE" || return 1
  echo "Saved $FILE"
  echo "Fill in layout, [fans] and [tested] so others can tell whether it fits their server."
}

# Checks every line of a profile, and when all are right copies it into server.conf, groups.conf and
# fans.conf : the parts the profile has replace those parts, groups it does not name are kept
function load_profile() {
  local FILE
  if ! FILE=$(find_profile "${1:-}"); then
    echo "No profile \"${1:-}\". These are available:"
    list_profiles
    return 1
  fi
  load_setup || return 1
  local BASE SECTION KEY VALUE NOTE PROBLEM WORD LINE ERRORS="" SETTINGS=""
  BASE=$(profile_base_file "$FILE")
  [ -z "$BASE" ] || [ -r "$BASE" ] || ERRORS+="  [server] base : there is no $BASE"$'\n'
  local -a LINES=()
  local -A HAS=() SLOTS=() ZONES=() ZONE_FANS=()
  local SLOT
  for SLOT in "${SERVER_SLOT_NAMES[@]}"; do SLOTS[$SLOT]=1; done
  while IFS='|' read -r SECTION KEY VALUE NOTE; do
    [ -n "$KEY" ] || continue
    PROBLEM=""
    case "$SECTION" in
      server)
        case "$KEY" in
          vendor|model|idrac|cpus|layout|base) ;;
          fans) [[ "$VALUE" =~ ^[0-9]*$ ]] || PROBLEM="fans must be a number" ;;
          *) PROBLEM="$KEY is not a server setting (vendor, model, idrac, cpus, fans, layout, base)" ;;
        esac
        ;;
      fans) [[ "$KEY" =~ ^fan\ +[0-9]+$ ]] || PROBLEM="\"$KEY\" : expected \"fan <number> = <where it sits>\"" ;;
      bays)
        for WORD in $(zone_numbers "$VALUE"); do
          [[ "$WORD" =~ ^[0-9]+$ ]] || PROBLEM="bays must be numbers or ranges (not ${WORD#bad:})"
        done
        ;;
      slots)
        if [[ "$KEY" =~ ^slot\ +([A-Za-z0-9_-]+)$ ]]; then
          SLOTS[${BASH_REMATCH[1]}]=1
          for WORD in $VALUE; do is_a_pci_port "$WORD" || PROBLEM="\"$WORD\" is not a PCIe port like 0000:80:03.0"; done
        else
          PROBLEM="\"$KEY\" : expected \"slot <name> = <ports>\""
        fi
        ;;
      zones) ZONES[$KEY]=1; PROBLEM=$(zone_places_problem "$VALUE" profile) ;;
      "zone fans") ZONE_FANS[$KEY]=1; PROBLEM=$(zone_fans_line_problem "$VALUE") ;;
      groups)
        [[ "$KEY" =~ ^[A-Za-z0-9_-]+$ ]] || PROBLEM="a group name is letters, digits, dashes and underscores"
        [ -n "$PROBLEM" ] || PROBLEM=$(group_line_problem "$VALUE")
        ;;
      settings)
        if [[ " $PROFILE_SETTINGS " == *" $KEY "* ]]; then SETTINGS+="  -e $KEY=$VALUE"$'\n'
        else PROBLEM="$KEY is not a setting a profile may carry ($PROFILE_SETTINGS)"; fi
        ;;
      tested) ;;
      *) PROBLEM="[$SECTION] is not a profile section (server, fans, bays, slots, zones, zone fans, groups, settings, tested)" ;;
    esac
    if [ -n "$PROBLEM" ]; then ERRORS+="  [$SECTION] $KEY : $PROBLEM"$'\n'; continue; fi
    HAS[$SECTION]=1
    LINES+=("$SECTION|$KEY|$VALUE|$NOTE")
  done <<< "$(read_profile "$FILE")"
  # Slots may be named after the zones that use them, and in the base
  for KEY in "${!ZONES[@]}"; do
    for LINE in "${LINES[@]}"; do
      [[ "$LINE" == "zones|$KEY|"* ]] || continue
      VALUE=${LINE#zones|"$KEY"|}; VALUE=${VALUE%|*}
      for SLOT in $(zone_place_words "$VALUE" slot); do
        [ -n "${SLOTS[$SLOT]:-}" ] || ERRORS+="  [zones] $KEY : slot $SLOT is not in [slots]"$'\n'
      done
    done
    [ -n "${ZONE_FANS[$KEY]:-}" ] || ERRORS+="  [zones] $KEY : no line for it in [zone fans]"$'\n'
  done
  for KEY in "${!ZONE_FANS[@]}"; do
    [ -n "${ZONES[$KEY]:-}" ] || ERRORS+="  [zone fans] $KEY : no zone of that name in [zones]"$'\n'
  done
  if [ -n "$ERRORS" ]; then
    printf "%s is not a valid profile, nothing was changed:\n%s" "$FILE" "$ERRORS"
    return 1
  fi
  [ -n "${HAS[fans]:-}" ] && SERVER_FAN_POSITION=()
  [ -n "${HAS[bays]:-}" ] && { SERVER_BAY_AREAS=(); SERVER_BAYS=(); SERVER_BAY_NOTE=(); }
  [ -n "${HAS[slots]:-}" ] && { SERVER_SLOT_NAMES=(); SERVER_SLOT_PORTS=(); SERVER_SLOT_NOTE=(); }
  if [ -n "${HAS[zones]:-}" ]; then
    EXTRA_ZONE_NAMES=()
    EXTRA_ZONE_BAYS=(); EXTRA_ZONE_SLOTS=(); EXTRA_ZONE_CPUS=(); EXTRA_ZONE_DEVICES=(); EXTRA_ZONE_NOTE=()
    EXTRA_ZONE_FANS=(); EXTRA_ZONE_BIAS=(); EXTRA_ZONE_FANS_NOTE=()
  fi
  for LINE in "${LINES[@]}"; do
    IFS='|' read -r SECTION KEY VALUE NOTE <<< "$LINE"
    case "$SECTION" in
      fans|bays|slots|zones) set_server_line "$SECTION" "$KEY" "$VALUE" "$NOTE" ;;
      "zone fans") set_zone_fans_line "$KEY" "$VALUE" "$NOTE" ;;
      groups) set_group_line "$KEY" "$VALUE" "$NOTE" ;;
    esac
  done
  SERVER_SETTING=()
  SERVER_SETTING[profile]=$(profile_name "$FILE")
  SERVER_SETTING[model]=$(profile_value "$FILE" server model)
  SERVER_SETTING[fans]=$(profile_value "$FILE" server fans)
  write_fan_config || return 1
  echo "Loaded $(profile_name "$FILE") ($FILE)"
  local -r LAYOUT=$(profile_value "$FILE" server layout)
  [ -n "$LAYOUT" ] && echo "  layout: $LAYOUT"
  [ -n "$BASE" ] && print_tested model "$BASE"
  print_tested "${BASE:+layout}" "$FILE"
  local -r THIS_MODEL=$(this_server_model)
  if [ -n "$THIS_MODEL" ] && [ -n "${SERVER_SETTING[model]}" ] && [ "${THIS_MODEL,,}" != "${SERVER_SETTING[model],,}" ]; then
    echo "Note: this profile was made on a ${SERVER_SETTING[model]}, this server is a $THIS_MODEL."
  fi
  echo "Written to server.conf, groups.conf and fans.conf in $FAN_CONFIG_DIRECTORY : the controller uses them on its next check."
  (( ${#EXTRA_ZONE_NAMES[@]} > 0 )) && echo "See where every device landed with: fan-setup show zones"
  if [ -n "$SETTINGS" ]; then
    echo "Set these in your container template (they can't be changed from inside the container), then recreate it:"
    printf "  -e EXTRA_DEVICES=true\n%s" "$SETTINGS"
  fi
  return 0
}

# --- show, move, group, zone, slot, forget --------------------------------------------------------
# Small commands for the config files, so nobody has to edit them by hand (they still can). Each one
# loads the files, changes one thing, checks it, and writes the files back

# The words of one kind a zone's places hold : bay, slot, cpu or device. Usage : zone_place_words PLACES KIND
function zone_place_words() {
  local -r KEY=" places"
  EXTRA_ZONE_BAYS[$KEY]=""; EXTRA_ZONE_SLOTS[$KEY]=""; EXTRA_ZONE_CPUS[$KEY]=""; EXTRA_ZONE_DEVICES[$KEY]=""
  parse_zone_places "$KEY" "$1"
  case "$2" in
    bay) echo "${EXTRA_ZONE_BAYS[$KEY]}" ;;
    slot) echo "${EXTRA_ZONE_SLOTS[$KEY]}" ;;
    cpu) echo "${EXTRA_ZONE_CPUS[$KEY]}" ;;
    device) echo "${EXTRA_ZONE_DEVICES[$KEY]}" ;;
  esac
  unset "EXTRA_ZONE_BAYS[$KEY]" "EXTRA_ZONE_SLOTS[$KEY]" "EXTRA_ZONE_CPUS[$KEY]" "EXTRA_ZONE_DEVICES[$KEY]"
}

# The words of LIST that are not in REMOVE, each once, on one line. Usage : words_without LIST REMOVE
function words_without() {
  local WORD KEPT=" "
  local -r REMOVE=" ${2//$'\n'/ } "
  for WORD in $1; do
    [[ "$REMOVE" == *" $WORD "* || "$KEPT" == *" $WORD "* ]] || KEPT+="$WORD "
  done
  trimmed "$KEPT"
}

# The device id a name or id stands for, or nothing
function device_id_of() {
  local ID
  for ID in "${EXTRA_DEVICE_IDS[@]}"; do
    [[ "$1" == "$ID" || "${1,,}" == "${EXTRA_DEVICE_NAME[$ID],,}" ]] && { echo "$ID"; return 0; }
  done
  return 1
}

# Take the places in PLACES out of ZONE.
# Usage : remove_zone_places ZONE PLACES
function remove_zone_places() {
  local -r ZONE="$1" PLACES="$2"
  local HAVE GONE
  HAVE=$(zone_numbers "${EXTRA_ZONE_BAYS[$ZONE]:-}")
  GONE=$(zone_place_words "$PLACES" bay)
  GONE=$(zone_numbers "$GONE")
  EXTRA_ZONE_BAYS[$ZONE]=$(words_without "$HAVE" "$GONE")
  HAVE=$(zone_numbers "${EXTRA_ZONE_CPUS[$ZONE]:-}")
  GONE=$(zone_place_words "$PLACES" cpu)
  GONE=$(zone_numbers "$GONE")
  EXTRA_ZONE_CPUS[$ZONE]=$(words_without "$HAVE" "$GONE")
  GONE=$(zone_place_words "$PLACES" slot)
  EXTRA_ZONE_SLOTS[$ZONE]=$(words_without "${EXTRA_ZONE_SLOTS[$ZONE]:-}" "$GONE")
  GONE=$(zone_place_words "$PLACES" device)
  EXTRA_ZONE_DEVICES[$ZONE]=$(words_without "${EXTRA_ZONE_DEVICES[$ZONE]:-}" "$GONE")
}

# What is wrong with a zone's places ("bays 12 13, slot 6, cpu 2, cache"), or nothing. A profile's
# zones are checked against the profile's own slots, and may name devices this server does not have.
# Usage : zone_places_problem PLACES [profile]
function zone_places_problem() {
  local -r PLACES="$1" MODE="${2:-}"
  local WORD WORDS
  [ -n "$(trimmed "$PLACES")" ] || { echo "no places, e.g. bays 12 13, slot 6, cpu 2"; return; }
  WORDS=$(zone_place_words "$PLACES" bay)
  for WORD in $(zone_numbers "$WORDS"); do
    [[ "$WORD" =~ ^[0-9]+$ ]] || { echo "bays must be numbers or ranges, e.g. bays 0 1 2 or bays 0-2"; return; }
  done
  WORDS=$(zone_place_words "$PLACES" cpu)
  for WORD in $(zone_numbers "$WORDS"); do
    [[ "$WORD" =~ ^[0-9]+$ ]] || { echo "cpu must be a CPU number, e.g. cpu 1"; return; }
  done
  [ "$MODE" == profile ] && return 0
  for WORD in $(zone_place_words "$PLACES" slot); do
    [ -n "${SERVER_SLOT_PORTS[$WORD]:-}" ] || { echo "there is no slot $WORD yet : name it with fan-setup slot $WORD <port>"; return; }
  done
  for WORD in $(zone_place_words "$PLACES" device); do
    device_id_of "$WORD" > /dev/null || { echo "\"$WORD\" is not a place (bays, slot, cpu) or a device in devices.list"; return; }
  done
}

# "bays 12 13 slot 6 cache" (words, commas optional) as a zone's places : "bays 12 13, slot 6, cache"
function places_from_words() {
  local WORD KIND="" OUT=""
  for WORD in "$@"; do
    WORD=${WORD%,}
    [ -n "$WORD" ] || continue
    case "$WORD" in
      bay|bays|slot|slots|cpu|cpus) OUT+="${OUT:+, }$WORD"; KIND=$WORD ;;
      *)
        if [ -n "$KIND" ] && { [[ "$WORD" =~ ^[0-9]+(-[0-9]+)?$ ]] || { [[ "$KIND" == slot* ]] && [ -n "${SERVER_SLOT_PORTS[$WORD]:-}" ]; }; }; then
          OUT+=" $WORD"
        else
          OUT+="${OUT:+, }$WORD"; KIND=""
        fi
        ;;
    esac
  done
  echo "$OUT"
}

# Every device "bay 3", "bays 0-2", a name or an id stands for : one id per line, or "?word" for a word
# that stands for nothing
function devices_from_words() {
  local WORD ID BAY IN_BAYS=false FOUND
  for WORD in "$@"; do
    case "$WORD" in
      bay|bays) IN_BAYS=true; continue ;;
    esac
    if $IN_BAYS && [[ "$WORD" =~ ^[0-9]+(-[0-9]+)?$ ]]; then
      for BAY in $(zone_numbers "$WORD"); do
        FOUND=false
        for ID in "${EXTRA_DEVICE_IDS[@]}"; do
          [ "${EXTRA_DEVICE_BAY[$ID]:-}" == "$BAY" ] && { echo "$ID"; FOUND=true; }
        done
        $FOUND || echo "?bay $BAY"
      done
      continue
    fi
    IN_BAYS=false
    ID=$(device_id_of "$WORD") && echo "$ID" || echo "?$WORD"
  done
}

# Zones need the fan count to resolve : the one server.conf gives, as the controller would see it
function resolve_fan_zones_for_display() {
  local FANS=${SERVER_SETTING[fans]:-}
  [[ "$FANS" =~ ^[0-9]+$ ]] && (( FANS >= 2 && FANS <= 16 )) || FANS=16
  EXTRA_DEVICES_NUMBER_OF_FANS=$FANS
  LINE_INTERPOLATION_ENABLED=true
  PER_FAN_SPEEDS_REFUSED=false
  resolve_fan_zones
}

function show_groups() {
  echo "Groups (groups.conf) : use, start and critical °C, and the devices in each"
  printf "  %-10s %-4s %6s %9s  %s\n" GROUP USE START CRITICAL DEVICES
  local GROUP ID MEMBERS
  for GROUP in "${EXTRA_GROUP_NAMES[@]}"; do
    MEMBERS=""
    for ID in "${EXTRA_DEVICE_IDS[@]}"; do
      [ "$(extra_device_limits_group "$ID")" == "$GROUP" ] && MEMBERS+="${MEMBERS:+, }${EXTRA_DEVICE_NAME[$ID]}"
    done
    printf "  %-10s %-4s %6s %9s  %s%s\n" "$GROUP" "${EXTRA_GROUP_ENABLED[$GROUP]:-no}" "${EXTRA_GROUP_START[$GROUP]}°C" \
      "${EXTRA_GROUP_CRITICAL[$GROUP]}°C" "${MEMBERS:--}" "${EXTRA_GROUP_MODEL[$GROUP]:+ (new ${EXTRA_GROUP_MODEL[$GROUP]} join)}"
  done
}

function show_devices() {
  resolve_fan_zones_for_display
  echo "Devices (devices.list) : where each one is, and what it follows"
  local ID ENABLED START CRITICAL TEMPERATURE NAME WIDTH=4
  local -A SHOWN_NAME=()
  for ID in "${EXTRA_DEVICE_IDS[@]}"; do
    NAME=${EXTRA_DEVICE_NAME[$ID]}
    [ "${EXTRA_DEVICE_STATUS[$ID]:-present}" == present ] || NAME+=" (missing)"
    SHOWN_NAME[$ID]=$NAME
    (( ${#NAME} > WIDTH )) && WIDTH=${#NAME}
  done
  # printf pads by bytes and ° takes two, so a column of °C values is given one byte more than its title
  printf "  %-*s %-5s %-10s %-22s %5s %-4s %5s %8s  %s\n" "$WIDTH" NAME TYPE GROUP PLACE NOW USE START CRITICAL ZONE
  for ID in $(sorted_device_ids); do
    IFS="|" read -r ENABLED START CRITICAL <<< "$(extra_device_settings "$ID")"
    TEMPERATURE=$(read_extra_device_temperature "$ID")
    if [[ "$TEMPERATURE" =~ ^[0-9]+$ ]]; then printf -v TEMPERATURE "%6s" "$TEMPERATURE°C"
    else printf -v TEMPERATURE "%5s" "${TEMPERATURE:--}"; fi
    [ -n "${EXTRA_DEVICE_ENABLED[$ID]:-}${EXTRA_DEVICE_START[$ID]:-}${EXTRA_DEVICE_CRITICAL[$ID]:-}" ] && ENABLED+="*"
    printf "  %-*s %-5s %-10s %-22s %s %-4s %6s %9s  %s\n" "$WIDTH" "${SHOWN_NAME[$ID]}" "${EXTRA_DEVICE_TYPE[$ID]}" "${EXTRA_DEVICE_GROUP[$ID]}" \
      "$(device_place "$ID")" "$TEMPERATURE" "$ENABLED" "${START:+${START}°C}" "${CRITICAL:+${CRITICAL}°C}" "${EXTRA_DEVICE_ZONES[$ID]:-every fan}"
  done
  echo "  * settings of its own in devices.list"
}

function show_zones() {
  resolve_fan_zones_for_display
  echo "Zones (places in server.conf, fans in fans.conf) : what each zone's fans cool"
  if (( ${#EXTRA_ZONE_NAMES[@]} == 0 )); then
    echo "  none : every device drives every fan. Add one with: fan-setup zone <name> add bays 12 13"
    return 0
  fi
  local ZONE ID N MEMBERS WIDTH
  WIDTH=$(zone_name_width)
  for ZONE in "${EXTRA_ZONE_NAMES[@]}"; do
    MEMBERS=""
    for ID in "${EXTRA_DEVICE_IDS[@]}"; do
      [[ " ${EXTRA_DEVICE_ZONES[$ID]:-} " == *" $ZONE "* ]] && MEMBERS+="${MEMBERS:+, }${EXTRA_DEVICE_NAME[$ID]}"
    done
    for N in "${!CPU_ZONES[@]}"; do
      [[ " ${CPU_ZONES[$N]} " == *" $ZONE "* ]] && MEMBERS+="${MEMBERS:+, }CPU $N"
    done
    printf "  %-*s  fans %-6s %-8s %-26s %s\n" "$WIDTH" "$ZONE" "${EXTRA_ZONE_FANS[$ZONE]:--}" \
      "${EXTRA_ZONE_BIAS[$ZONE]:+bias ${EXTRA_ZONE_BIAS[$ZONE]}}" "$(zone_places_text "$ZONE")" "-> ${MEMBERS:-nothing found there}"
  done
  [ -n "$FAN_ZONE_PROBLEMS_TEXT" ] && echo "  Ignored: $FAN_ZONE_PROBLEMS_TEXT"
  return 0
}

function show_fans() {
  local FANS=${SERVER_SETTING[fans]:-}
  [[ "$FANS" =~ ^[0-9]+$ ]] || FANS=$(count_idrac_fans)
  echo "Fans : the zones that drive each one (fans.conf), and where it sits (server.conf)"
  local FAN ZONE WIDTH=14
  local -a ZONES=()
  for (( FAN = 1; FAN <= FANS; FAN++ )); do
    ZONES[FAN]=""
    for ZONE in "${EXTRA_ZONE_NAMES[@]}"; do
      [[ " $(zone_numbers "${EXTRA_ZONE_FANS[$ZONE]:-}" | tr '\n' ' ') " == *" $FAN "* ]] || continue
      ZONES[FAN]+="${ZONES[FAN]:+, }$ZONE${EXTRA_ZONE_BIAS[$ZONE]:+ +${EXTRA_ZONE_BIAS[$ZONE]}}"
    done
    (( ${#ZONES[FAN]} > WIDTH )) && WIDTH=${#ZONES[FAN]}
  done
  for (( FAN = 1; FAN <= FANS; FAN++ )); do
    printf "  fan %-2s  %-*s  %s\n" "$FAN" "$WIDTH" "${ZONES[FAN]:-the curve only}" "${SERVER_FAN_POSITION[$FAN]:-}"
  done
}

function show_slots() {
  echo "Slots (server.conf) : the CPU port each slot hangs off, and the cards found there"
  local SLOT ID PORT CARDS
  local -A NAMED=()
  for SLOT in "${SERVER_SLOT_NAMES[@]}"; do
    CARDS=""
    for PORT in ${SERVER_SLOT_PORTS[$SLOT]}; do
      NAMED[$PORT]=1
      for ID in "${EXTRA_DEVICE_IDS[@]}"; do
        [ "${EXTRA_DEVICE_PORT[$ID]:-}" == "$PORT" ] && CARDS+="${CARDS:+, }${EXTRA_DEVICE_NAME[$ID]}"
      done
    done
    printf "  slot %-3s %-28s %-22s %s\n" "$SLOT" "${SERVER_SLOT_PORTS[$SLOT]}" "${CARDS:--}" "${SERVER_SLOT_NOTE[$SLOT]:+# ${SERVER_SLOT_NOTE[$SLOT]}}"
  done
  local -A PORT_CARDS=()
  for ID in "${EXTRA_DEVICE_IDS[@]}"; do
    PORT=${EXTRA_DEVICE_PORT[$ID]:-}
    [ -n "$PORT" ] && [ -z "${NAMED[$PORT]:-}" ] && PORT_CARDS[$PORT]+="${PORT_CARDS[$PORT]:+, }${EXTRA_DEVICE_NAME[$ID]}"
  done
  for PORT in $(printf '%s\n' "${!PORT_CARDS[@]}" | sort); do
    printf "  %-8s %-28s %s\n" "no slot" "$PORT" "${PORT_CARDS[$PORT]}"
  done
  (( ${#PORT_CARDS[@]} == 0 )) || echo "  Name one with: fan-setup slot <name> <port or device>  (the name on the riser, e.g. 6)"
  return 0
}

function show_setup() {
  load_setup || return 1
  local -r WHAT="${1:-all}"
  case "$WHAT" in
    groups) show_groups ;;
    devices) show_devices ;;
    zones) show_zones ;;
    fans) show_fans ;;
    slots) show_slots ;;
    all)
      echo "Server: ${SERVER_SETTING[model]:-$(this_server_model)}${SERVER_SETTING[profile]:+, profile ${SERVER_SETTING[profile]}} ($FAN_CONFIG_DIRECTORY)"
      echo ""; show_groups; echo ""; show_devices; echo ""; show_zones; echo ""; show_fans; echo ""; show_slots
      ;;
    *) echo "Usage: fan-setup show [groups | devices | zones | fans | slots]"; return 2 ;;
  esac
  [ -z "$FAN_CONFIG_PROBLEMS" ] || { echo ""; printf '%s' "$FAN_CONFIG_PROBLEMS" | sed 's/^/Ignored : /'; }
  return 0
}

# "fan-setup move cache cache2 to fast" or "move bays 0-3 to array2"
function move_devices() {
  load_setup || return 1
  local -r USAGE="Usage: fan-setup move <device | bay N | bays N-M> [...] to <group>"
  local -a WHAT=()
  while (( $# > 0 )) && [ "$1" != to ]; do WHAT+=("$1"); shift; done
  local -r GROUP="${2:-}"
  if (( ${#WHAT[@]} == 0 )) || [ -z "$GROUP" ] || (( $# != 2 )); then echo "$USAGE"; return 2; fi
  if [[ " ${EXTRA_GROUP_NAMES[*]} " != *" $GROUP "* ]]; then
    echo "There is no group \"$GROUP\" (${EXTRA_GROUP_NAMES[*]}). Make it first, e.g.: fan-setup group $GROUP yes 40 55"
    return 1
  fi
  local ID MOVED="" UNKNOWN=""
  local -a IDS=()
  mapfile -t IDS < <(devices_from_words "${WHAT[@]}")
  for ID in "${IDS[@]}"; do
    [[ "$ID" == "?"* ]] && UNKNOWN+="${UNKNOWN:+, }${ID#?}"
  done
  if [ -n "$UNKNOWN" ]; then
    echo "Nothing was moved : no device $UNKNOWN (see fan-setup show devices)"
    return 1
  fi
  for ID in "${IDS[@]}"; do
    EXTRA_DEVICE_GROUP[$ID]=$GROUP
    MOVED+="${MOVED:+, }${EXTRA_DEVICE_NAME[$ID]}"
  done
  write_devices_list || return 1
  echo "Moved $MOVED to $GROUP (start ${EXTRA_GROUP_START[$GROUP]}°C, critical ${EXTRA_GROUP_CRITICAL[$GROUP]}°C, use ${EXTRA_GROUP_ENABLED[$GROUP]})"
}

# "fan-setup group array2 yes 40 55 [model ST4000*]", "group hdd no" or "group array2 delete"
function change_group() {
  load_setup || return 1
  local -r NAME="${1:-}" USAGE="Usage: fan-setup group <name> <yes|no> [<start> <critical> [model <pattern>]] | fan-setup group <name> delete"
  shift
  if ! [[ "$NAME" =~ ^[A-Za-z0-9_-]+$ ]] || (( $# == 0 )); then echo "$USAGE"; return 2; fi
  local -r EXISTS=$([[ " ${EXTRA_GROUP_NAMES[*]} " == *" $NAME "* ]] && echo true || echo false)
  local ID VALUE PROBLEM
  if [ "$1" == delete ]; then
    $EXISTS || { echo "There is no group $NAME"; return 1; }
    [[ " $EXTRA_DEVICE_TYPES " == *" $NAME "* ]] && { echo "$NAME is a type's own group : every $NAME device starts there, so it stays"; return 1; }
    local -a KEPT=()
    for VALUE in "${EXTRA_GROUP_NAMES[@]}"; do [ "$VALUE" == "$NAME" ] || KEPT+=("$VALUE"); done
    EXTRA_GROUP_NAMES=("${KEPT[@]}")
    for ID in "${EXTRA_DEVICE_IDS[@]}"; do
      [ "${EXTRA_DEVICE_GROUP[$ID]}" == "$NAME" ] && EXTRA_DEVICE_GROUP[$ID]=${EXTRA_DEVICE_TYPE[$ID]}
    done
    write_groups_conf && write_devices_list || return 1
    echo "Deleted group $NAME : its devices are back in their type's group"
    return 0
  fi
  if (( $# == 1 )); then
    $EXISTS || { echo "There is no group $NAME yet : give its limits, e.g. fan-setup group $NAME yes 40 55"; return 1; }
    VALUE="$1 ${EXTRA_GROUP_START[$NAME]} ${EXTRA_GROUP_CRITICAL[$NAME]}"
    [ -n "${EXTRA_GROUP_MODEL[$NAME]:-}" ] && VALUE+=" : model ${EXTRA_GROUP_MODEL[$NAME]}"
  elif (( $# == 3 )); then
    VALUE="$1 $2 $3"
  elif (( $# >= 5 )) && [ "$4" == model ]; then
    VALUE="$1 $2 $3 : model ${*:5}"
  else
    echo "$USAGE"; return 2
  fi
  PROBLEM=$(group_line_problem "$VALUE")
  [ -z "$PROBLEM" ] || { echo "Nothing was changed : $PROBLEM"; return 1; }
  set_group_line "$NAME" "$VALUE" "${EXTRA_GROUP_NOTE[$NAME]:-}"
  write_groups_conf || return 1
  echo "$NAME = $VALUE"
  $EXISTS || echo "Move devices into it with: fan-setup move <device or bay N> to $NAME"
}

# "fan-setup zone rear-left add bays 12 13 slot 6", "remove ...", "fans 1 2", "bias 10" or "delete"
function change_zone() {
  load_setup || return 1
  local -r ZONE="${1:-}" ACTION="${2:-}"
  local -r USAGE="Usage: fan-setup zone <name> add <places> | remove <places> | fans <numbers> | bias <points> | delete
  places : bays 12 13, slot 6, cpu 2, or a device name"
  if ! [[ "$ZONE" =~ ^[A-Za-z0-9_-]+$ ]] || [ -z "$ACTION" ]; then echo "$USAGE"; return 2; fi
  shift 2
  local -r EXISTS=$([[ " ${EXTRA_ZONE_NAMES[*]} " == *" $ZONE "* ]] && echo true || echo false)
  local PLACES PROBLEM WORD
  case "$ACTION" in
    add)
      PLACES=$(places_from_words "$@")
      PROBLEM=$(zone_places_problem "$PLACES")
      [ -z "$PROBLEM" ] || { echo "Nothing was changed : $PROBLEM"; return 1; }
      add_zone_name "$ZONE"
      parse_zone_places "$ZONE" "$PLACES"
      # Each place once
      EXTRA_ZONE_BAYS[$ZONE]=$(words_without "${EXTRA_ZONE_BAYS[$ZONE]}" "")
      EXTRA_ZONE_SLOTS[$ZONE]=$(words_without "${EXTRA_ZONE_SLOTS[$ZONE]}" "")
      EXTRA_ZONE_CPUS[$ZONE]=$(words_without "${EXTRA_ZONE_CPUS[$ZONE]}" "")
      EXTRA_ZONE_DEVICES[$ZONE]=$(words_without "${EXTRA_ZONE_DEVICES[$ZONE]}" "")
      ;;
    remove)
      $EXISTS || { echo "There is no zone $ZONE"; return 1; }
      PLACES=$(places_from_words "$@")
      PROBLEM=$(zone_places_problem "$PLACES" profile)
      [ -z "$PROBLEM" ] || { echo "Nothing was changed : $PROBLEM"; return 1; }
      remove_zone_places "$ZONE" "$PLACES"
      ;;
    fans)
      PROBLEM=$(zone_fans_line_problem "fans $*")
      [ -z "$PROBLEM" ] || { echo "Nothing was changed : $PROBLEM"; return 1; }
      add_zone_name "$ZONE"
      EXTRA_ZONE_FANS[$ZONE]="$*"
      ;;
    bias)
      $EXISTS || { echo "There is no zone $ZONE : give it places and fans first"; return 1; }
      PROBLEM=$(zone_fans_line_problem "fans 1 : bias ${1:-}")
      if [ -n "$PROBLEM" ] || (( $# != 1 )); then echo "Nothing was changed : bias must be 0 to $MAXIMUM_FAN_SPEED_BIAS"; return 1; fi
      EXTRA_ZONE_BIAS[$ZONE]=$1
      [ "$1" == 0 ] && EXTRA_ZONE_BIAS[$ZONE]=""
      ;;
    delete)
      $EXISTS || { echo "There is no zone $ZONE"; return 1; }
      local -a ZONES_KEPT=()
      for WORD in "${EXTRA_ZONE_NAMES[@]}"; do [ "$WORD" == "$ZONE" ] || ZONES_KEPT+=("$WORD"); done
      EXTRA_ZONE_NAMES=("${ZONES_KEPT[@]}")
      ;;
    *) echo "$USAGE"; return 2 ;;
  esac
  write_server_conf && write_fans_conf || return 1
  if [ "$ACTION" == delete ]; then
    echo "Deleted zone $ZONE : what was in it drives every fan again"
  else
    echo "$ZONE = $(zone_places_text "$ZONE")${EXTRA_ZONE_FANS[$ZONE]:+ : fans ${EXTRA_ZONE_FANS[$ZONE]}}${EXTRA_ZONE_BIAS[$ZONE]:+, bias ${EXTRA_ZONE_BIAS[$ZONE]}}"
    [ -n "${EXTRA_ZONE_FANS[$ZONE]:-}" ] || echo "It has no fans yet : fan-setup zone $ZONE fans <numbers>"
  fi
}

# "fan-setup slot 6 0000:00:02.2 0000:00:02.3", "slot 4 i915" (the port the device hangs off) or
# "slot 4 delete"
function change_slot() {
  load_setup || return 1
  local -r SLOT="${1:-}"
  if ! [[ "$SLOT" =~ ^[A-Za-z0-9_-]+$ ]] || (( $# < 2 )); then
    echo "Usage: fan-setup slot <name> <port | device> [...] | fan-setup slot <name> delete   (ports: fan-setup show slots)"
    return 2
  fi
  shift
  local WORD ID PORTS="" OTHER KEPT
  if [ "$1" == delete ]; then
    [ -n "${SERVER_SLOT_PORTS[$SLOT]:-}" ] || { echo "There is no slot $SLOT"; return 1; }
    local -a SLOTS_KEPT=()
    for WORD in "${SERVER_SLOT_NAMES[@]}"; do [ "$WORD" == "$SLOT" ] || SLOTS_KEPT+=("$WORD"); done
    SERVER_SLOT_NAMES=("${SLOTS_KEPT[@]}")
    unset "SERVER_SLOT_PORTS[$SLOT]"
    write_server_conf || return 1
    echo "Deleted slot $SLOT"
    return 0
  fi
  for WORD in "$@"; do
    if is_a_pci_port "$WORD"; then
      PORTS+="${PORTS:+ }$WORD"
    elif ID=$(device_id_of "$WORD") && [ -n "${EXTRA_DEVICE_PORT[$ID]:-}" ]; then
      [[ " $PORTS " == *" ${EXTRA_DEVICE_PORT[$ID]} "* ]] || PORTS+="${PORTS:+ }${EXTRA_DEVICE_PORT[$ID]}"
    else
      echo "Nothing was changed : \"$WORD\" is not a port like 0000:80:03.0 or a card in devices.list"
      return 1
    fi
  done
  # A port belongs to one slot : taken from any other that had it
  for OTHER in "${SERVER_SLOT_NAMES[@]}"; do
    [ "$OTHER" == "$SLOT" ] && continue
    KEPT=""
    for WORD in ${SERVER_SLOT_PORTS[$OTHER]}; do [[ " $PORTS " == *" $WORD "* ]] || KEPT+="${KEPT:+ }$WORD"; done
    SERVER_SLOT_PORTS[$OTHER]=$KEPT
  done
  [[ " ${SERVER_SLOT_NAMES[*]} " == *" $SLOT "* ]] || SERVER_SLOT_NAMES+=("$SLOT")
  SERVER_SLOT_PORTS[$SLOT]=$PORTS
  write_server_conf || return 1
  echo "slot $SLOT = $PORTS"
}

# "fan-setup forget old-disk" : drops a device marked missing from devices.list
function forget_devices() {
  load_setup || return 1
  (( $# > 0 )) || { echo "Usage: fan-setup forget <device> [...]   (a device marked missing)"; return 2; }
  local WORD ID FORGOTTEN=""
  local -A DROP=()
  for WORD in "$@"; do
    ID=$(device_id_of "$WORD") || { echo "Nothing was changed : no device $WORD"; return 1; }
    if [ "${EXTRA_DEVICE_STATUS[$ID]:-present}" == present ]; then
      echo "Nothing was changed : $WORD is still here, so a rescan would add it back. Pull it first, or set enabled=no for it"
      return 1
    fi
    DROP[$ID]=1
    FORGOTTEN+="${FORGOTTEN:+, }${EXTRA_DEVICE_NAME[$ID]}"
  done
  local -a KEPT=()
  for ID in "${EXTRA_DEVICE_IDS[@]}"; do [ -n "${DROP[$ID]:-}" ] || KEPT+=("$ID"); done
  EXTRA_DEVICE_IDS=("${KEPT[@]}")
  write_devices_list || return 1
  echo "Forgot $FORGOTTEN"
}

# --- fan test -------------------------------------------------------------------------------------
# Writes test.state : the controller reads it on its next check. See extra_devices.sh

# "4", "3,4" or "3-4" : prints the fan numbers, nothing when it is not a list of fans
function fan_numbers() {
  local PART FAN
  [[ "$1" =~ ^[0-9]+([,-][0-9]+)*$ ]] || return 1
  for PART in ${1//,/ }; do
    if [[ "$PART" == *-* ]]; then
      for (( FAN = 10#${PART%-*}; FAN <= 10#${PART#*-}; FAN++ )); do echo "$FAN"; done
    else
      echo "$((10#$PART))"
    fi
  done
}

function show_fan_test() {
  local NOW ENDS_AT
  NOW=$(extra_devices_now)
  if [ "$FAN_TEST_ENABLED" == yes ] && [[ "$FAN_TEST_ENDS" =~ ^[0-9]+$ ]] && (( FAN_TEST_ENDS > NOW )); then
    ENDS_AT=$(date -d "@$FAN_TEST_ENDS" '+%H:%M')
    echo "Test on, $(( (FAN_TEST_ENDS - NOW + 59) / 60 )) min left (ends $ENDS_AT): $(describe_fan_test)"
  else
    echo "No test running. Start one with: fan-test on fan 4 +20 for 30"
  fi
}

function fan_test() {
  load_fan_config || { echo "No $DEVICES_LIST yet : run fan-setup first"; return 1; }
  local -r USAGE="Usage: fan-test on fan <N> <+X | -X | X> [fan <N> <value> ...] [for <minutes>] | fan-test off | fan-test | fan-test map [plan]"
  case "${1:-}" in
    ""|status)
      show_fan_test
      return 0
      ;;
    off)
      FAN_TEST_ENABLED=no
      write_fan_test_state || return 1
      echo "Test off. The controller goes back to normal on its next check."
      return 0
      ;;
    on) shift ;;
    map)
      shift
      fan_map "$@"
      return
      ;;
    *) echo "$USAGE"; return 2 ;;
  esac
  local MINUTES=$FAN_TEST_DEFAULT_MINUTES FANS VALUE FAN ERRORS=""
  local -A CHANGES=()
  while (( $# > 0 )); do
    case "$1" in
      fan|fans)
        FANS=$(fan_numbers "${2:-}") || { ERRORS+="  \"${2:-}\" is not a fan number, e.g. 4, 3,4 or 3-4"$'\n'; shift $(( $# < 2 ? $# : 2 )); continue; }
        VALUE=${3:-}
        if ! is_a_fan_test_value "$VALUE"; then
          ERRORS+="  \"$VALUE\" is not a fan value : +20 adds 20 points, -10 takes 10 off, 70 holds the fan at 70%"$'\n'
        fi
        for FAN in $FANS; do
          (( FAN >= 1 && FAN <= 16 )) || { ERRORS+="  fan $FAN : fans are numbered from 1 to 16 at most"$'\n'; continue; }
          CHANGES[$FAN]=$VALUE
        done
        shift $(( $# < 3 ? $# : 3 ))
        ;;
      for)
        MINUTES=${2%min}; MINUTES=${MINUTES%m}
        if ! [[ "$MINUTES" =~ ^[0-9]+$ ]] || (( 10#$MINUTES < 1 || 10#$MINUTES > FAN_TEST_MAXIMUM_MINUTES )); then
          ERRORS+="  \"${2:-}\" is not a test length : minutes, from 1 to $FAN_TEST_MAXIMUM_MINUTES"$'\n'
          MINUTES=$FAN_TEST_DEFAULT_MINUTES
        fi
        MINUTES=$((10#$MINUTES))
        shift $(( $# < 2 ? $# : 2 ))
        ;;
      *)
        ERRORS+="  \"$1\" : expected \"fan\" or \"for\""$'\n'
        shift
        ;;
    esac
  done
  (( ${#CHANGES[@]} > 0 )) || ERRORS+="  no fan to change, e.g. fan-test on fan 4 +20"$'\n'
  if [ -n "$ERRORS" ]; then
    printf "Nothing was changed:\n%s%s\n" "$ERRORS" "$USAGE"
    return 2
  fi
  FAN_TEST_FANS=()
  for FAN in "${!CHANGES[@]}"; do FAN_TEST_FANS[$FAN]=${CHANGES[$FAN]}; done
  FAN_TEST_ENABLED=yes
  FAN_TEST_ENDS=$(( $(extra_devices_now) + MINUTES * 60 ))
  write_fan_test_state || return 1
  show_fan_test
  echo "The controller applies it on its next check, and goes back to normal on its own when it ends."
  [ "${EXTRA_DEVICES:-false}" == true ] || echo "Note: EXTRA_DEVICES is not true in this container, so the controller ignores the test."
}

# --- fan map --------------------------------------------------------------------------------------
# "fan-test map" : finds which fans cool which device, unattended, on top of the running controller.
# Every fan is held at MAP_BASE, then sets of neighbouring fans (each fan alone, then pairs, threes and
# fours) are raised MAP_BOOST points for MAP_STEP minutes, with MAP_REST minutes back at MAP_BASE between
# them. Each step is compared with the rest just before it, so a room warming through the afternoon
# does not count. Every reading goes to a CSV file, and the result is a table of how far each device
# cooled in each step, with the smallest set of fans that does most of the work. It drives the fans
# through test.state like "fan-test on", so the controller's safety stays in charge, and stops
# early when a CPU or a device gets half way from its start to its critical temperature (where the
# controller stops holding test fans below the curve), or when "fan-test off" is run
MAP_SAMPLE_SECONDS="${MAP_SAMPLE_SECONDS:-30}"
MAP_DIRECTORY="${MAP_DIRECTORY:-$FAN_CONFIG_DIRECTORY/fan-map}"

# ipmitool as the controller runs it, from the container's own IDRAC_* settings
function map_ipmitool() {
  if [ "${IDRAC_HOST:-local}" == local ]; then
    ipmitool "$@"
  else
    IPMI_PASSWORD="${IDRAC_PASSWORD:-}" ipmitool -I lanplus -H "$IDRAC_HOST" -U "${IDRAC_USERNAME:-root}" -E "$@"
  fi
}

# The sets of fans a map raises, one per line ("1", "1 2", ...) : neighbours only, up to 4 at a time,
# and never every fan
function map_steps() {
  local -r FAN_COUNT="$1"
  local SIZE FIRST FAN SET
  for (( SIZE = 1; SIZE <= 4 && SIZE < FAN_COUNT; SIZE++ )); do
    for (( FIRST = 1; FIRST + SIZE - 1 <= FAN_COUNT; FIRST++ )); do
      SET=""
      for (( FAN = FIRST; FAN < FIRST + SIZE; FAN++ )); do SET+="${SET:+ }$FAN"; done
      echo "$SET"
    done
  done
}

# "1 2 3" reads "fans 1-3", "4" reads "fan 4"
function map_step_name() {
  local -a SET
  read -r -a SET <<< "$1"
  if (( ${#SET[@]} == 1 )); then echo "fan ${SET[0]}"; else echo "fans ${SET[0]}-${SET[-1]}"; fi
}

# Holds every fan at BASE, and the fans in RAISED at BASE + BOOST, for MINUTES (plus two minutes of
# slack : the map moves on before then)
function map_hold() {
  local -r FAN_COUNT="$1" BASE="$2" RAISED="$3" BOOST="$4" MINUTES="$5"
  local FAN NOW
  FAN_TEST_FANS=()
  for (( FAN = 1; FAN <= FAN_COUNT; FAN++ )); do FAN_TEST_FANS[$FAN]=$BASE; done
  for FAN in $RAISED; do FAN_TEST_FANS[$FAN]=$(( BASE + BOOST )); done
  NOW=$(extra_devices_now)
  FAN_TEST_ENABLED=yes
  FAN_TEST_ENDS=$(( NOW + (MINUTES + 2) * 60 ))
  write_fan_test_state
}

# One reading of everything into MAP_READING : "inlet exhaust cpu... device..." in the order of the CSV
# heading, "-" for what could not be read. Sets MAP_TOO_HOT when something is half way from its start to
# its critical. Globals, not an echo : a $(...) caller would lose MAP_TOO_HOT
function map_reading() {
  local NAME VALUE ID TEMPERATURE CRITICAL ENABLED START READING=""
  local -r CPU_LIMIT=$(( (${CPU_TEMPERATURE_THRESHOLD_TO_START_LINE_INTERPOLATION:-50} + ${CPU_TEMPERATURE_THRESHOLD:-70} + 1) / 2 ))
  local INLET="-" EXHAUST="-" CPUS=""
  MAP_TOO_HOT=""
  while IFS='|' read -r NAME _ _ _ VALUE; do
    NAME=$(trimmed "$NAME"); VALUE=${VALUE//[!0-9]/}
    [ -n "$VALUE" ] || continue
    case "$NAME" in
      *Inlet*) INLET=$VALUE ;;
      *Exhaust*) EXHAUST=$VALUE ;;
      *)
        CPUS+="${CPUS:+ }$VALUE"
        (( VALUE >= CPU_LIMIT )) && MAP_TOO_HOT="a CPU at ${VALUE}°C, half way to its threshold"
        ;;
    esac
  done <<< "$(map_ipmitool sdr type temperature 2>/dev/null | grep degrees)"
  READING="$INLET $EXHAUST $CPUS"
  for ID in "${MAP_DEVICE_IDS[@]}"; do
    TEMPERATURE=$(read_extra_device_temperature "$ID")
    [[ "$TEMPERATURE" =~ ^[0-9]+$ ]] || TEMPERATURE="-"
    IFS="|" read -r ENABLED START CRITICAL <<< "$(extra_device_settings "$ID")"
    if [[ "$TEMPERATURE" =~ ^[0-9]+$ && "$START" =~ ^[0-9]+$ && "$CRITICAL" =~ ^[0-9]+$ ]] && (( 2 * TEMPERATURE >= START + CRITICAL )); then
      MAP_TOO_HOT="${EXTRA_DEVICE_NAME[$ID]} at ${TEMPERATURE}°C, half way from its start to its critical"
    fi
    READING+=" $TEMPERATURE"
  done
  MAP_READING=$READING
}

# Runs one phase : holds the fans, logs a reading every MAP_SAMPLE_SECONDS, and leaves the mean of the
# last two readings of each column, times ten, in MAP_PHASE_END (one value per column, "-" when unread)
function map_phase() {
  local -r LABEL="$1" FAN_COUNT="$2" BASE="$3" RAISED="$4" BOOST="$5" MINUTES="$6"
  map_hold "$FAN_COUNT" "$BASE" "$RAISED" "$BOOST" "$MINUTES"
  local -r SAMPLES=$(( MINUTES * 60 / MAP_SAMPLE_SECONDS > 2 ? MINUTES * 60 / MAP_SAMPLE_SECONDS : 2 ))
  local I TIME READING PREVIOUS="" COLUMN HELD_SPEEDS="" FAN
  for (( FAN = 1; FAN <= FAN_COUNT; FAN++ )); do HELD_SPEEDS+="${HELD_SPEEDS:+/}${FAN_TEST_FANS[$FAN]}"; done
  for (( I = 1; I <= SAMPLES; I++ )); do
    sleep "${MAP_SLEEP_SECONDS:-$MAP_SAMPLE_SECONDS}"
    # "fan-test off", or the controller switching the test off, ends the map
    load_fan_config
    if [ "$FAN_TEST_ENABLED" != yes ]; then MAP_STOPPED="the test was switched off"; return 1; fi
    map_reading
    READING=$MAP_READING
    printf -v TIME '%(%Y-%m-%d %H:%M:%S)T' -1
    echo "$TIME,$LABEL,$HELD_SPEEDS,${READING// /,}" >> "$MAP_CSV"
    if [ -n "$MAP_TOO_HOT" ]; then MAP_STOPPED="$MAP_TOO_HOT"; return 1; fi
    [ "$I" -eq "$((SAMPLES - 1))" ] && PREVIOUS=$READING
  done
  local -a LAST BEFORE
  read -r -a LAST <<< "$READING"
  read -r -a BEFORE <<< "${PREVIOUS:-$READING}"
  MAP_PHASE_END=()
  for COLUMN in "${!LAST[@]}"; do
    if [[ "${LAST[$COLUMN]}" =~ ^[0-9]+$ && "${BEFORE[$COLUMN]}" =~ ^[0-9]+$ ]]; then
      MAP_PHASE_END+=("$(( (LAST[COLUMN] + BEFORE[COLUMN]) * 5 ))")
    else
      MAP_PHASE_END+=("-")
    fi
  done
}

# "-2.5" from -25
function map_tenths() {
  local -r VALUE="$1"
  local SIGN=""
  (( VALUE < 0 )) && SIGN="-"
  echo "$SIGN$(( ${VALUE#-} / 10 )).$(( ${VALUE#-} % 10 ))"
}

function fan_map() {
  local BASE=30 BOOST=30 STEP=8 REST=4 SETTLE=10 PLAN_ONLY=false
  while (( $# > 0 )); do
    case "$1" in
      plan) PLAN_ONLY=true; shift ;;
      base|boost|step|rest|settle)
        if ! [[ "${2:-}" =~ ^[0-9]+$ ]]; then echo "\"$1\" needs a whole number after it"; return 2; fi
        case "$1" in base) BASE=$2 ;; boost) BOOST=$2 ;; step) STEP=$2 ;; rest) REST=$2 ;; settle) SETTLE=$2 ;; esac
        shift 2
        ;;
      *) echo "Usage: fan-test map [plan] [base <%>] [boost <points>] [step <minutes>] [rest <minutes>] [settle <minutes>]"; return 2 ;;
    esac
  done
  if (( BASE < 20 || BASE + BOOST > 100 || BOOST < 10 || STEP < 2 || REST < 1 || SETTLE < 2 )); then
    echo "Base 20% or more, boost 10 points or more, base + boost 100 at most, step 2 minutes or more, rest and settle at least 1 and 2"
    return 2
  fi
  load_fan_config || { echo "No $DEVICES_LIST yet : run fan-setup first"; return 1; }
  local FAN_COUNT
  FAN_COUNT=$(map_ipmitool sdr type fan 2>/dev/null | grep -c 'RPM')
  if (( FAN_COUNT < 2 || FAN_COUNT > 16 )); then
    echo "The iDRAC reports $FAN_COUNT fan RPM sensors : a map needs 2 to 16 fans it can set one by one"
    return 1
  fi
  local -a STEPS
  mapfile -t STEPS < <(map_steps "$FAN_COUNT")
  local -r MINUTES=$(( SETTLE + ${#STEPS[@]} * (STEP + REST) ))
  echo "Fan map : $FAN_COUNT fans, every fan at ${BASE}%, ${#STEPS[@]} steps raising fans to $((BASE + BOOST))% for $STEP minutes, $REST minutes back at ${BASE}% after each."
  local SET NAMES=""
  for SET in "${STEPS[@]}"; do NAMES+="${NAMES:+, }$(map_step_name "$SET")"; done
  echo "About $((MINUTES / 60)) h $((MINUTES % 60)) min in all. Steps: $NAMES"
  $PLAN_ONLY && return 0
  if [ "${EXTRA_DEVICES:-false}" != true ]; then
    echo "EXTRA_DEVICES is not true in this container : the controller would ignore the map's fan settings"
    return 1
  fi
  # The devices that can be read now, spun-down drives included : they read "-" until they spin up
  local ID
  MAP_DEVICE_IDS=()
  local HEADING="time,step,fans %,inlet,exhaust"
  local CPU_COUNT I
  CPU_COUNT=$(map_ipmitool sdr type temperature 2>/dev/null | grep degrees | grep -vc -e Inlet -e Exhaust)
  for (( I = 1; I <= CPU_COUNT; I++ )); do HEADING+=",CPU $I"; done
  for ID in "${EXTRA_DEVICE_IDS[@]}"; do
    [ "${EXTRA_DEVICE_STATUS[$ID]:-present}" == present ] || continue
    MAP_DEVICE_IDS+=("$ID")
    HEADING+=",${EXTRA_DEVICE_NAME[$ID]//,/ }"
  done
  mkdir -p "$MAP_DIRECTORY" || return 1
  local STAMP
  printf -v STAMP '%(%Y%m%d-%H%M)T' -1
  MAP_CSV="$MAP_DIRECTORY/fan-map-$STAMP.csv"
  local -r REPORT="$MAP_DIRECTORY/fan-map-$STAMP.txt"
  echo "$HEADING" > "$MAP_CSV"
  echo "Readings in $MAP_CSV, the result in $REPORT. Stop it any time with: fan-test off"
  MAP_STOPPED=""
  local -a BASELINE STEP_DELTAS=()
  IFS=',' read -r -a MAP_COLUMNS <<< "$HEADING"
  MAP_COLUMNS=("${MAP_COLUMNS[@]:3}")
  if map_phase "settle" "$FAN_COUNT" "$BASE" "" 0 "$SETTLE"; then
    BASELINE=("${MAP_PHASE_END[@]}")
    local NAME COLUMN DELTAS
    for SET in "${STEPS[@]}"; do
      NAME=$(map_step_name "$SET")
      echo "  $NAME"
      map_phase "$NAME" "$FAN_COUNT" "$BASE" "$SET" "$BOOST" "$STEP" || break
      DELTAS=""
      for COLUMN in "${!MAP_COLUMNS[@]}"; do
        if [[ "${BASELINE[$COLUMN]}" =~ ^[0-9]+$ && "${MAP_PHASE_END[$COLUMN]}" =~ ^[0-9]+$ ]]; then
          DELTAS+=" $(( MAP_PHASE_END[COLUMN] - BASELINE[COLUMN] ))"
        else
          DELTAS+=" -"
        fi
      done
      STEP_DELTAS+=("$SET|${DELTAS# }")
      map_phase "rest after $NAME" "$FAN_COUNT" "$BASE" "" 0 "$REST" || break
      BASELINE=("${MAP_PHASE_END[@]}")
    done
  fi
  FAN_TEST_ENABLED=no
  write_fan_test_state
  map_report "$FAN_COUNT" "$BASE" "$BOOST" "$STEP" "${STEP_DELTAS[@]}" > "$REPORT"
  cat "$REPORT"
  echo "The fans are back to normal."
  [ -z "$MAP_STOPPED" ]
}

# The result : how far each reading moved in each step, and for each device the smallest set of fans
# that does at least three quarters of the best cooling any set gave it. Arguments : the fan count,
# base, boost and step length, then one "set|deltas" per step (tenths of a degree, one per column)
function map_report() {
  local -r FAN_COUNT="$1" BASE="$2" BOOST="$3" STEP="$4"
  shift 4
  local -a SETS=() ROWS=()
  local ENTRY
  for ENTRY in "$@"; do SETS+=("${ENTRY%%|*}"); ROWS+=("${ENTRY#*|}"); done
  echo "Fan map of a $FAN_COUNT-fan server, $(date '+%Y-%m-%d %H:%M')"
  echo "Every fan at ${BASE}%, then each set of fans at $((BASE + BOOST))% for $STEP minutes. The numbers are how far"
  echo "each reading moved by the end of the step, in °C, against the rest just before it : negative is cooler."
  [ -n "$MAP_STOPPED" ] && echo "Stopped early : $MAP_STOPPED. The steps it finished are below."
  echo ""
  local LINE SET COLUMN CELL
  printf -v LINE '%-18s' "fans raised"
  for SET in "${SETS[@]}"; do
    CELL=${SET// /-}; [[ "$CELL" == *-* ]] && CELL="${CELL%%-*}-${CELL##*-}"
    printf -v CELL '%8s' "$CELL"; LINE+=$CELL
  done
  echo "$LINE"
  local -a DELTAS
  local I VALUE
  for COLUMN in "${!MAP_COLUMNS[@]}"; do
    printf -v LINE '%-18s' "${MAP_COLUMNS[$COLUMN]:0:18}"
    for I in "${!ROWS[@]}"; do
      read -r -a DELTAS <<< "${ROWS[$I]}"
      VALUE=${DELTAS[$COLUMN]}
      [ "$VALUE" == "-" ] || VALUE=$(map_tenths "$VALUE")
      printf -v CELL '%8s' "$VALUE"; LINE+=$CELL
    done
    echo "$LINE"
  done
  echo ""
  echo "Suggested fans for each place (the fewest that give at least 3/4 of the best cooling). Put a"
  echo "place's fans in fans.conf with : fan-setup zone <name> fans <numbers>"
  local BEST BEST_SET CHOSEN CHOSEN_VALUE SIZE CHOSEN_SIZE
  # Inlet air comes from the room : the fans don't move it, so it is left out
  for (( COLUMN = 1; COLUMN < ${#MAP_COLUMNS[@]}; COLUMN++ )); do
    BEST=0; BEST_SET=""
    for I in "${!ROWS[@]}"; do
      read -r -a DELTAS <<< "${ROWS[$I]}"
      VALUE=${DELTAS[$COLUMN]}
      [[ "$VALUE" =~ ^-?[0-9]+$ ]] || continue
      if (( VALUE < BEST )); then BEST=$VALUE; BEST_SET=${SETS[$I]}; fi
    done
    if (( BEST > -10 )); then
      printf '  %-18s no set of fans moved it 1 °C or more : leave it to every fan\n' "${MAP_COLUMNS[$COLUMN]:0:18}"
      continue
    fi
    CHOSEN=""; CHOSEN_SIZE=99; CHOSEN_VALUE=0
    for I in "${!ROWS[@]}"; do
      read -r -a DELTAS <<< "${ROWS[$I]}"
      VALUE=${DELTAS[$COLUMN]}
      [[ "$VALUE" =~ ^-?[0-9]+$ ]] || continue
      (( VALUE * 4 <= BEST * 3 )) || continue
      read -r -a SIZE <<< "${SETS[$I]}"
      if (( ${#SIZE[@]} < CHOSEN_SIZE )) || { (( ${#SIZE[@]} == CHOSEN_SIZE )) && (( VALUE < CHOSEN_VALUE )); }; then
        CHOSEN=${SETS[$I]}; CHOSEN_SIZE=${#SIZE[@]}; CHOSEN_VALUE=$VALUE
      fi
    done
    # One substitution per statement : see issue #188 in functions.sh's set_log_timestamp()
    CHOSEN_VALUE=$(map_tenths "$CHOSEN_VALUE")
    BEST=$(map_tenths "$BEST")
    BEST_SET=$(map_step_name "$BEST_SET")
    printf '  %-18s fans %-8s (%s °C ; the best was %s °C with %s)\n' "${MAP_COLUMNS[$COLUMN]:0:18}" "$CHOSEN" "$CHOSEN_VALUE" "$BEST" "$BEST_SET"
  done
  echo ""
  echo "Exhaust and the CPUs are there to show what a set costs elsewhere. Readings change slowly on"
  echo "spinning drives, so a longer step (fan-test map step 15) gives clearer numbers for them."
}

# --- starting from a profile, or from nothing ------------------------------------------------------
# The first run offers a profile made on the same model. When there is none, it says how to build one :
# by hand (PROFILE-GUIDE.md), or with an AI assistant fed by "fan-setup ai-prompt"

# How many fans the iDRAC reports, counted the way the controller counts them : 0 when it can't be asked
function count_idrac_fans() {
  map_ipmitool sdr type fan 2>/dev/null | grep -c 'RPM' || true
}

function print_how_to_build_a_profile() {
  cat <<'HOW'
Without a profile, every enabled device drives every fan. That is safe : zones only let the server run
quieter, by raising just the fans in front of what is warm. Two ways to build a profile, both in
PROFILE-GUIDE.md :

  With an AI assistant
    docker exec <container> fan-setup ai-prompt
    prints one block to paste into any AI chat : what a profile is, and this server's fans, sensors
    and devices (no serial numbers). The assistant asks what it can't see, then writes the profile.

  By hand
    1. Which side is fan 1 :  docker exec <container> fan-test on fan 1 +40 for 3   (listen, or watch the iDRAC)
    2. Where the drives are : docker exec <container> fan-setup show devices   (PLACE column), then blink
                              a middle drive from the iDRAC to learn the bay order
    3. Where the cards are :  docker exec <container> fan-setup show slots, the riser labels and the
                              diagram under the lid ; name them with fan-setup slot <name> <device>
    4. Which fans cool what : docker exec -d <container> fan-test map   (about 4 hours, unattended)
    5. Make the zones :       fan-setup zone <name> add bays 12 13 slot 6, then fan-setup zone <name> fans 1 2
    6. Save it :              docker exec <container> fan-setup save-profile <name>

  Check the result any time with : docker exec <container> fan-setup check
HOW
}

# First run : offers each profile made on this model, and loads the one taken. Says how to build one
# when there is none
function offer_a_profile() {
  local -r MODEL=$(this_server_model)
  local -r FANS=$(count_idrac_fans)
  local -a MATCHES=()
  mapfile -t MATCHES < <(matching_profiles "$MODEL" "$FANS")
  echo ""
  if (( ${#MATCHES[@]} == 0 )); then
    echo "No profile matches this server (${MODEL:-model unknown}, $FANS fans)."
    print_how_to_build_a_profile
    return 0
  fi
  local NAME FILE LAYOUT ZONES ANSWER
  for NAME in "${MATCHES[@]}"; do
    FILE=$(find_profile "$NAME")
    LAYOUT=$(profile_value "$FILE" server layout)
    ZONES=$(read_profile "$FILE" | grep -c '^zones|' || true)
    echo "Profile $NAME fits this $MODEL${LAYOUT:+ : $LAYOUT}"
    read -r -p "  Load its group limits and $ZONES fan zones? [y/n] " ANSWER
    if [[ "$ANSWER" =~ ^(y|Y|yes)$ ]]; then
      load_profile "$NAME" | sed 's/^/  /'
      return 0
    fi
  done
  echo "No profile loaded."
  print_how_to_build_a_profile
}

# A config file without its comments, for the AI prompt
function config_file_body() {
  [ -r "$1" ] && grep -v '^[[:space:]]*#' "$1" | sed '/^[[:space:]]*$/d; s/^/  /'
}

# "fan-setup ai-prompt" : the prompt in profiles/AI-PROMPT.md, then this server's facts, with no
# serial number, address or password
function print_ai_prompt() {
  local -r PROMPT="$APP_DIRECTORY/profiles/AI-PROMPT.md"
  [ -r "$PROMPT" ] || { echo "No $PROMPT in this container"; return 1; }
  cat "$PROMPT"
  echo ""
  echo "Model: $(this_server_model)"
  echo "CPUs: $(grep '^physical id' /proc/cpuinfo 2>/dev/null | sort -u | wc -l)"
  echo ""
  echo "Fans (ipmitool sdr type fan):"
  map_ipmitool sdr type fan 2>/dev/null | sed 's/^/  /'
  echo ""
  echo "Temperature sensors (ipmitool sdr type temperature):"
  map_ipmitool sdr type temperature 2>/dev/null | sed 's/^/  /'
  echo ""
  echo "Devices this container reads (NOW is the temperature now, PUBLISHED the limit the device gives,"
  echo "PORT the CPU port a card hangs off):"
  print_discovered_devices --without-ids
  local KEY FILE
  echo ""
  echo "Container settings now:"
  for KEY in $PROFILE_SETTINGS MONITORING_ONLY_MODE; do
    [ -n "${!KEY:-}" ] && echo "  $KEY=${!KEY}"
  done
  for FILE in "$SERVER_CONF" "$GROUPS_CONF" "$FANS_CONF"; do
    [ -r "$FILE" ] || continue
    echo ""
    echo "${FILE##*/} now:"
    config_file_body "$FILE"
  done
  local LATEST_MAP=""
  for KEY in "$MAP_DIRECTORY"/fan-map-*.txt; do
    [ -f "$KEY" ] && LATEST_MAP=$KEY
  done
  echo ""
  if [ -n "$LATEST_MAP" ]; then
    echo "Latest fan map ($(basename "$LATEST_MAP")):"
    sed 's/^/  /' "$LATEST_MAP"
  else
    echo "No fan map yet."
  fi
}

# --- fan-setup check ------------------------------------------------------------------------------
# Reads everything this fork depends on and says, line by line, whether it is right. Changes nothing

function check_line() {
  printf "  %-4s %s\n" "$1" "$2"
}

function check_setup() {
  local PROBLEMS=0 MODEL FANS AGE GROUP ID PRESENT ENABLED MISSING BAYS=0 NOW LINE
  echo "Checking this container's setup (nothing is changed):"
  MODEL=$(this_server_model)
  if [ -n "$MODEL" ]; then check_line OK "server: $MODEL"
  else check_line "--" "server model unknown (/sys/class/dmi/id/product_name is not readable)"; fi

  FANS=$(count_idrac_fans)
  if (( FANS >= 2 && FANS <= 16 )); then
    check_line OK "iDRAC answers and reports $FANS fans"
  elif (( FANS == 0 )); then
    check_line "!!" "the iDRAC did not answer or reports no fans : check IDRAC_HOST, IDRAC_USERNAME and IDRAC_PASSWORD"
    PROBLEMS=$(( PROBLEMS + 1 ))
  else
    check_line "--" "the iDRAC reports $FANS fans : zones, the bias and fan tests need 2 to 16"
  fi

  if is_extra_devices_enabled; then check_line OK "EXTRA_DEVICES=true"
  else check_line "!!" "EXTRA_DEVICES is not true : the controller ignores the config files, zones and tests"; PROBLEMS=$(( PROBLEMS + 1 )); fi
  if [ "${MONITORING_ONLY_MODE:-false}" == true ]; then
    check_line "--" "MONITORING_ONLY_MODE=true : the controller logs what it would do and leaves the fans to Dell"
  fi
  if [ -n "${HIGH_FAN_SPEED:-}" ]; then check_line OK "fan curve: ${FAN_SPEED:-?}% to ${HIGH_FAN_SPEED}%, CPUs ${CPU_TEMPERATURE_THRESHOLD_TO_START_LINE_INTERPOLATION:-?} to ${CPU_TEMPERATURE_THRESHOLD:-?}°C"
  else check_line "!!" "HIGH_FAN_SPEED is not set : there is no curve, so devices and zones can't raise the fans"; PROBLEMS=$(( PROBLEMS + 1 )); fi

  if [ -d "$UNRAID_EMHTTP" ]; then
    AGE=$(unraid_disks_age)
    if [ -z "$AGE" ]; then
      check_line "!!" "$UNRAID_EMHTTP is mapped but has no disks.ini : map the host's /var/local/emhttp there"; PROBLEMS=$(( PROBLEMS + 1 ))
    elif (( AGE <= EXTRA_DEVICES_UNRAID_MAX_AGE )); then
      check_line OK "Unraid drive readings, ${AGE}s old"
    else
      check_line "!!" "Unraid drive readings are ${AGE}s old (more than ${EXTRA_DEVICES_UNRAID_MAX_AGE}s) : drive temperatures are not trusted"; PROBLEMS=$(( PROBLEMS + 1 ))
    fi
  else
    check_line "--" "no Unraid readings at $UNRAID_EMHTTP : hard drives can't be read (expected off Unraid)"
  fi

  if ! load_fan_config 2> /dev/null; then
    check_line "!!" "no $DEVICES_LIST yet : run fan-setup"
    PROBLEMS=$(( PROBLEMS + 1 ))
  else
    add_missing_type_groups
    [ -n "${SERVER_SETTING[profile]:-}" ] && check_line OK "profile: ${SERVER_SETTING[profile]}"
    while IFS= read -r LINE; do
      [ -n "$LINE" ] || continue
      check_line "!!" "ignored, $LINE"
      PROBLEMS=$(( PROBLEMS + 1 ))
    done <<< "$FAN_CONFIG_PROBLEMS"
    for GROUP in "${EXTRA_GROUP_NAMES[@]}"; do
      PRESENT=0; MISSING=""
      for ID in "${EXTRA_DEVICE_IDS[@]}"; do
        [ "$(extra_device_limits_group "$ID")" == "$GROUP" ] || continue
        if [ "${EXTRA_DEVICE_STATUS[$ID]:-present}" == present ]; then
          PRESENT=$(( PRESENT + 1 ))
          [ -n "${EXTRA_DEVICE_BAY[$ID]:-}" ] && BAYS=$(( BAYS + 1 ))
        else
          MISSING+="${MISSING:+, }${EXTRA_DEVICE_NAME[$ID]}"
        fi
      done
      (( PRESENT > 0 )) || [ -n "$MISSING" ] || continue
      ENABLED=${EXTRA_GROUP_ENABLED[$GROUP]:-no}
      if [ "$ENABLED" == yes ]; then
        check_line OK "group $GROUP: $PRESENT found, drive the fans from ${EXTRA_GROUP_START[$GROUP]}°C, critical ${EXTRA_GROUP_CRITICAL[$GROUP]}°C"
      else
        check_line "--" "group $GROUP: $PRESENT found, watched only (fan-setup group $GROUP yes to use them)"
      fi
      if [ -n "$MISSING" ]; then
        check_line "!!" "  missing: $MISSING : a missing enabled device raises the fans ; fan-setup forget <name> once it is gone for good"
        PROBLEMS=$(( PROBLEMS + 1 ))
      fi
    done
    if (( BAYS > 0 )); then check_line OK "$BAYS drives report their bay"
    else check_line "--" "no drive reports a bay : zones can still name drives by name"; fi
    local UNNAMED=""
    for ID in "${EXTRA_DEVICE_IDS[@]}"; do
      [ -n "${EXTRA_DEVICE_PORT[$ID]:-}" ] && [ -z "$(slot_of_port "${EXTRA_DEVICE_PORT[$ID]}")" ] && UNNAMED+="${UNNAMED:+, }${EXTRA_DEVICE_NAME[$ID]}"
    done
    [ -n "$UNNAMED" ] && check_line "--" "cards in no named slot: $UNNAMED (fan-setup show slots)"

    # The zones as the controller would take them, with this server's fan count
    EXTRA_DEVICES_FAN_RPM_SENSORS=$FANS
    EXTRA_DEVICES_NUMBER_OF_FANS=0
    (( FANS >= 2 && FANS <= 16 )) && EXTRA_DEVICES_NUMBER_OF_FANS=$FANS
    LINE_INTERPOLATION_ENABLED=false
    [ -n "${HIGH_FAN_SPEED:-}" ] && LINE_INTERPOLATION_ENABLED=true
    PER_FAN_SPEEDS_REFUSED=false
    if (( ${#EXTRA_ZONE_NAMES[@]} > 0 )); then
      local ZONES_TEXT
      ZONES_TEXT=$(start_fan_zones)
      if [[ "$ZONES_TEXT" == *"Ignored"* ]]; then
        check_line "!!" "fan zones:"; PROBLEMS=$(( PROBLEMS + 1 ))
      else
        check_line OK "fan zones:"
      fi
      echo "$ZONES_TEXT" | sed '1d; s/^/       /'
      [[ "$ZONES_TEXT" == "Fan zones: Ignored"* ]] && echo "       ${ZONES_TEXT#Fan zones: }"
    else
      check_line "--" "no fan zones : every enabled device drives every fan"
    fi

    NOW=$(extra_devices_now)
    if [ "$FAN_TEST_ENABLED" == yes ] && [[ "$FAN_TEST_ENDS" =~ ^[0-9]+$ ]] && (( FAN_TEST_ENDS > NOW )); then
      check_line "--" "a fan test is running ($(describe_fan_test)) : fan-test off ends it"
    fi
  fi

  local -a MATCHES=()
  mapfile -t MATCHES < <(matching_profiles "$MODEL" "$FANS")
  if (( ${#MATCHES[@]} > 0 )); then check_line "--" "profiles for this model: ${MATCHES[*]} (fan-setup load-profile <name>)"
  else check_line "--" "no profile for this model yet : see fan-setup ai-prompt and PROFILE-GUIDE.md"; fi

  echo ""
  if (( PROBLEMS == 0 )); then
    echo "No problems found. To check that single fans can be set : fan-setup check fans"
  else
    echo "$PROBLEMS to fix (the lines marked !!)."
  fi
  (( PROBLEMS == 0 ))
}

# Every fan's RPM, "9360 9360 ..." in fan order
function read_fan_rpms() {
  map_ipmitool sdr type fan 2>/dev/null | awk -F'|' '/RPM/ { split($5, A, " "); printf "%s ", A[1] }'
}

CHECK_FANS_WAIT_SECONDS="${CHECK_FANS_WAIT_SECONDS:-120}"

# "fan-setup --check fans" : raises fan 1 for a short test through the running controller, and says
# whether fan 1 sped up more than the others. It shows the iDRAC takes single-fan commands and that the
# controller applies them
function check_fans() {
  load_fan_config || { echo "No $DEVICES_LIST yet : run fan-setup first"; return 1; }
  local NOW
  NOW=$(extra_devices_now)
  if [ "$FAN_TEST_ENABLED" == yes ] && [[ "$FAN_TEST_ENDS" =~ ^[0-9]+$ ]] && (( FAN_TEST_ENDS > NOW )); then
    echo "A fan test is running ($(describe_fan_test)). End it with fan-test off, then check again."
    return 1
  fi
  local -a BEFORE=() AFTER=()
  read -r -a BEFORE <<< "$(read_fan_rpms)"
  if (( ${#BEFORE[@]} < 2 )); then
    echo "The iDRAC reports ${#BEFORE[@]} fan RPM readings : single fans can't be checked."
    return 1
  fi
  echo "Raising fan 1 by 20 points for $(( CHECK_FANS_WAIT_SECONDS / 60 )) min, through the running controller..."
  FAN_TEST_FANS=()
  FAN_TEST_FANS[1]=+20
  FAN_TEST_ENABLED=yes
  FAN_TEST_ENDS=$(( NOW + CHECK_FANS_WAIT_SECONDS + 60 ))
  write_fan_test_state || return 1
  sleep "$CHECK_FANS_WAIT_SECONDS"
  read -r -a AFTER <<< "$(read_fan_rpms)"
  load_fan_config
  FAN_TEST_ENABLED=no
  write_fan_test_state
  local FAN RISE OTHERS_HIGHEST=0 FAN_1_RISE=0 LINE=""
  for (( FAN = 1; FAN <= ${#BEFORE[@]}; FAN++ )); do
    RISE=$(( ${AFTER[FAN - 1]:-0} - ${BEFORE[FAN - 1]} ))
    LINE+="  fan $FAN: ${BEFORE[FAN - 1]} -> ${AFTER[FAN - 1]:--} RPM"$'\n'
    if (( FAN == 1 )); then FAN_1_RISE=$RISE
    elif (( RISE > OTHERS_HIGHEST )); then OTHERS_HIGHEST=$RISE; fi
  done
  printf "%s" "$LINE"
  # 20 points is about 3000 RPM on a fan that tops out near 18000 : 1000 more than any other fan is clear
  if (( FAN_1_RISE >= OTHERS_HIGHEST + 1000 )); then
    echo "OK : fan 1 rose on its own. Zones, the bias and fan tests can work here. The test is off."
    return 0
  fi
  echo "Fan 1 did not rise on its own. The test is off. Either:"
  echo "  - the controller is not applying it : it must be running, with EXTRA_DEVICES=true and"
  echo "    MONITORING_ONLY_MODE not true (its log says \"Test on\" when it picks a test up), or"
  echo "  - this iDRAC refuses single-fan commands : the controller's log then says \"could not be set on"
  echo "    its own\". Everything else works ; leave out zones and the bias."
  return 1
}

# The test suite loads the functions above without running anything
[ "${1:-}" == "--source-only" ] && return 0

# Run as "fan-test", this script is "fan-setup test"
[ "${0##*/}" == fan-test ] && set -- test "$@"

readonly USAGE="Usage: fan-setup [show [what] | move ... to <group> | group ... | zone ... | slot ... | forget <device>
                 | list | rescan | check [fans] | profiles | load-profile <name> | save-profile <name>
                 | ai-prompt | test ...]   (see the top of fan-setup.sh, or EXTRA-DEVICES.md)"
COMMAND="${1:-}"
(( $# > 0 )) && shift
case "${COMMAND#--}" in
  test) fan_test "$@"; exit ;;
  show) show_setup "$@"; exit ;;
  move) move_devices "$@"; exit ;;
  group) change_group "$@"; exit ;;
  zone) change_zone "$@"; exit ;;
  slot) change_slot "$@"; exit ;;
  forget) forget_devices "$@"; exit ;;
  list) print_discovered_devices; exit 0 ;;
  rescan) convert_devices_conf; rescan_extra_devices && echo "Written to $FAN_CONFIG_DIRECTORY"; exit ;;
  profiles) list_profiles; exit 0 ;;
  save-profile) save_profile "${1:-}"; exit ;;
  load-profile) load_profile "${1:-}"; exit ;;
  check) if [ "${1:-}" == fans ]; then check_fans; else check_setup; fi; exit ;;
  ai-prompt) print_ai_prompt; exit ;;
  help|-h) echo "$USAGE"; exit 0 ;;
  "") ;;
  *) echo "$USAGE"; exit 2 ;;
esac

echo "Devices this container can read:"
print_discovered_devices
echo ""
convert_devices_conf
rescan_extra_devices | sed 's/^/  /'
# Before the group questions, so they show the limits a profile brings
offer_a_profile
load_setup || exit 1

NEEDS_EDITING=false
for GROUP in "${EXTRA_GROUP_NAMES[@]}"; do
  MEMBERS=""
  for ID in "${EXTRA_DEVICE_IDS[@]}"; do
    [ "$(extra_device_limits_group "$ID")" == "$GROUP" ] && [ "${EXTRA_DEVICE_STATUS[$ID]:-present}" == present ] && MEMBERS+="${MEMBERS:+, }${EXTRA_DEVICE_NAME[$ID]}"
  done
  [ -n "$MEMBERS" ] || continue
  TITLE=$(extra_device_group_title "$GROUP")
  echo ""
  echo "Group $GROUP${TITLE:+ ($TITLE)}: $MEMBERS"
  echo "  start ${EXTRA_GROUP_START[$GROUP]}°C, critical ${EXTRA_GROUP_CRITICAL[$GROUP]}°C, currently ${EXTRA_GROUP_ENABLED[$GROUP]:-no}"
  read -r -p "  Let this group drive the fans with these limits? [y/n] " ANSWER
  case "$ANSWER" in
    y|Y|yes) EXTRA_GROUP_ENABLED[$GROUP]=yes ;;
    *) EXTRA_GROUP_ENABLED[$GROUP]=no; NEEDS_EDITING=true ;;
  esac
done
write_groups_conf

if $NEEDS_EDITING; then
  read -r -p "Open groups.conf to adjust the limits? [y/n] " ANSWER
  if [[ "$ANSWER" =~ ^(y|Y|yes)$ ]]; then
    if command -v "${EDITOR:-nano}" > /dev/null; then
      # The image sets no locale, and nano shows "°" as blanks without a UTF-8 one
      LC_ALL=C.UTF-8 "${EDITOR:-nano}" "$GROUPS_CONF"
    else
      echo "No editor in this container : edit $GROUPS_CONF from the host (it is in your mapped config folder)"
    fi
  fi
fi
echo "Saved in $FAN_CONFIG_DIRECTORY. The controller picks it up on its next check, and only when EXTRA_DEVICES=true."
echo "See it all with: fan-setup show    Check it with: fan-setup check"
