#!/bin/bash

# SPDX-FileCopyrightText: 2020-2026 Tigerblue77 and the Dell iDRAC fan controller Docker image contributors
# SPDX-License-Identifier: AGPL-3.0-only

# fan-setup : finds the devices whose temperature this container can read and writes them to
# DEVICES_CONF, then asks, group by group, whether to use them. Run it inside the container :
#
#   docker exec -it <container> fan-setup            find devices, then answer y/n per group
#   docker exec -it <container> fan-setup --rescan   only find new or removed devices
#   docker exec -it <container> fan-setup --list     show what is found right now, change nothing
#   docker exec <container> fan-setup --check         check the setup line by line, change nothing
#   docker exec <container> fan-setup --check fans    raise fan 1 for 2 minutes to prove single fans can be set
#   docker exec <container> fan-setup --ai-prompt     a prompt for an AI assistant to write this server's profile
#   docker exec <container> fan-setup --profiles                  list the server profiles to load
#   docker exec <container> fan-setup --save-profile <name>       save this setup as a profile
#   docker exec <container> fan-setup --load-profile <name|file>  apply a profile's limits, print its settings
#   docker exec <container> fan-test on fan 4 +20 for 30          nudge or hold single fans for a while
#   docker exec <container> fan-test off                          end the test now
#   docker exec <container> fan-test                              show the test that is running
#   docker exec -d <container> fan-test map                       find which fans cool which device (hours)
#
# "fan-test" is this same script under another name (a link in the image), the same as "fan-setup --test".
#
# The running controller picks up DEVICES_CONF changes on its next check.

APP_DIRECTORY="$(readlink -f "${BASH_SOURCE[0]}")"
APP_DIRECTORY="${APP_DIRECTORY%/*}"
[ -r "$APP_DIRECTORY/extra_devices.sh" ] || APP_DIRECTORY=/app
# shellcheck source=extra_devices.sh
source "$APP_DIRECTORY/extra_devices.sh"

# The devices found, one per line. "--without-ids" leaves out the ID column, which holds serial numbers
function print_discovered_devices() {
  local ID_COLUMN="%-34s "
  [ "${1:-}" == "--without-ids" ] && ID_COLUMN="%.0s"
  printf "  $ID_COLUMN%-6s %-22s %-24s %8s %9s %4s\n" "ID" "GROUP" "NAME" "MODEL" "NOW" "PUBLISHED" "BAY"
  local ID GROUP NAME MODEL SOURCE CRITICAL START TEMPERATURE BAY
  while IFS='|' read -r ID GROUP NAME MODEL SOURCE CRITICAL START TEMPERATURE BAY; do
    [ -n "$ID" ] || continue
    [[ "$TEMPERATURE" =~ ^[0-9]+$ ]] && TEMPERATURE="${TEMPERATURE}°C"
    printf "  $ID_COLUMN%-6s %-22s %-24s %8s %9s %4s\n" "$ID" "$GROUP" "${NAME:0:22}" "${MODEL:0:24}" "${TEMPERATURE:--}" "${CRITICAL:+${CRITICAL}°C}" "${BAY:--}"
  done <<< "$(discover_extra_devices)"
}

# --- server profiles ------------------------------------------------------------------------------
# A profile is one server's tested setup in a file anyone can share : what the server is, the settings
# that go in the container template, and the group limits and fan zones that go in devices.conf. It
# never holds a serial number or anything else that belongs to one machine. See PROFILE-GUIDE.md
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
    if (( ${#EXTRA_ZONE_NAMES[@]} > 0 )); then
      echo ""
      echo "# Fan zones : device names are this server's own, bays and CPUs fit any server of the same layout"
      write_fan_zones_section | sed -n '/^\[zone /,$p'
    fi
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
  local SECTION KEY VALUE GROUP ZONE N ERRORS="" SETTINGS="" NOTES=""
  declare -A PROFILE_START=() PROFILE_CRITICAL=() PROFILE_ENABLED=()
  declare -a PROFILE_ZONES=()
  declare -A PROFILE_ZONE_FANS=() PROFILE_ZONE_BAYS=() PROFILE_ZONE_DEVICES=() PROFILE_ZONE_CPUS=() PROFILE_ZONE_BIAS=()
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
      "zone "*)
        ZONE=$(trimmed "${SECTION#zone }")
        [[ " ${PROFILE_ZONES[*]} " == *" $ZONE "* ]] || PROFILE_ZONES+=("$ZONE")
        case "$KEY" in
          fans|bays|cpus)
            for N in $(zone_numbers "$VALUE"); do
              [[ "$N" =~ ^[0-9]+$ ]] || ERRORS+="  [$SECTION] $KEY must be numbers or ranges, e.g. 1 2 or 1-2 (not ${N#bad:})"$'\n'
            done
            case "$KEY" in fans) PROFILE_ZONE_FANS[$ZONE]=$VALUE ;; bays) PROFILE_ZONE_BAYS[$ZONE]=$VALUE ;; cpus) PROFILE_ZONE_CPUS[$ZONE]=$VALUE ;; esac
            ;;
          devices) PROFILE_ZONE_DEVICES[$ZONE]=$VALUE ;;
          bias)
            if [[ "$VALUE" =~ ^[0-9]+$ ]] && (( 10#$VALUE <= MAXIMUM_FAN_SPEED_BIAS )); then PROFILE_ZONE_BIAS[$ZONE]=$VALUE
            else ERRORS+="  [$SECTION] bias must be 0 to $MAXIMUM_FAN_SPEED_BIAS"$'\n'; fi
            ;;
          *) ERRORS+="  [$SECTION] $KEY is not a zone setting (fans, bays, devices, cpus, bias)"$'\n' ;;
        esac
        ;;
      *) ERRORS+="  [$SECTION] is not a profile section (server, settings, group <name>, zone <name>)"$'\n' ;;
    esac
  done <<< "$(read_profile "$FILE")"
  for ZONE in "${PROFILE_ZONES[@]}"; do
    [ -n "${PROFILE_ZONE_FANS[$ZONE]:-}" ] || ERRORS+="  [zone $ZONE] has no fans line"$'\n'
  done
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
  # A profile with zones replaces the zones in devices.conf ; one without leaves them as they are
  if (( ${#PROFILE_ZONES[@]} > 0 )); then
    EXTRA_ZONE_NAMES=("${PROFILE_ZONES[@]}")
    EXTRA_ZONE_FANS=(); EXTRA_ZONE_BAYS=(); EXTRA_ZONE_DEVICES=(); EXTRA_ZONE_CPUS=(); EXTRA_ZONE_BIAS=()
    for ZONE in "${PROFILE_ZONES[@]}"; do
      EXTRA_ZONE_FANS[$ZONE]=${PROFILE_ZONE_FANS[$ZONE]}
      [ -n "${PROFILE_ZONE_BAYS[$ZONE]:-}" ] && EXTRA_ZONE_BAYS[$ZONE]=${PROFILE_ZONE_BAYS[$ZONE]}
      [ -n "${PROFILE_ZONE_DEVICES[$ZONE]:-}" ] && EXTRA_ZONE_DEVICES[$ZONE]=${PROFILE_ZONE_DEVICES[$ZONE]}
      [ -n "${PROFILE_ZONE_CPUS[$ZONE]:-}" ] && EXTRA_ZONE_CPUS[$ZONE]=${PROFILE_ZONE_CPUS[$ZONE]}
      [ -n "${PROFILE_ZONE_BIAS[$ZONE]:-}" ] && EXTRA_ZONE_BIAS[$ZONE]=${PROFILE_ZONE_BIAS[$ZONE]}
    done
  fi
  write_devices_conf
  echo "Loaded $FILE"
  [ -n "$NOTES" ] && printf "%s" "$NOTES"
  local THIS_MODEL PROFILE_MODEL
  THIS_MODEL=$(read_trimmed "$EXTRA_DEVICES_SYS_ROOT/class/dmi/id/product_name")
  PROFILE_MODEL=$(read_profile "$FILE" | sed -n 's/^server|model|//p')
  if [ -n "$THIS_MODEL" ] && [ -n "$PROFILE_MODEL" ] && [ "$THIS_MODEL" != "$PROFILE_MODEL" ]; then
    echo "Note: this profile was made on a $PROFILE_MODEL, this server is a $THIS_MODEL."
  fi
  if (( ${#PROFILE_ZONES[@]} > 0 )); then
    echo "Group limits and ${#PROFILE_ZONES[@]} fan zones (${PROFILE_ZONES[*]}) written to $DEVICES_CONF : the controller uses them on its next check."
    echo "Check the zones' device names against yours with: fan-setup --list"
  else
    echo "Group limits written to $DEVICES_CONF : the controller uses them on its next check."
  fi
  if [ -n "$SETTINGS" ]; then
    echo "Set these in your container template (they can't be changed from inside the container), then recreate it:"
    printf "  -e EXTRA_DEVICES=true\n%s" "$SETTINGS"
  fi
}

# --- fan test -------------------------------------------------------------------------------------
# Writes DEVICES_CONF's [test] section : the controller reads it on its next check. See extra_devices.sh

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
  load_devices_conf || { echo "No $DEVICES_CONF yet : run fan-setup first"; return 1; }
  local -r USAGE="Usage: fan-test on fan <N> <+X | -X | X> [fan <N> <value> ...] [for <minutes>] | fan-test off | fan-test | fan-test map [plan]"
  case "${1:-}" in
    ""|status)
      show_fan_test
      return 0
      ;;
    off)
      FAN_TEST_ENABLED=no
      write_devices_conf || return 1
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
  write_devices_conf || return 1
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
# through the [test] section like "fan-test on", so the controller's safety stays in charge, and stops
# early when a CPU or a device gets half way from its start to its critical temperature (where the
# controller stops holding test fans below the curve), or when "fan-test off" is run
MAP_SAMPLE_SECONDS="${MAP_SAMPLE_SECONDS:-30}"
MAP_DIRECTORY="${MAP_DIRECTORY:-${DEVICES_CONF%/*}/fan-map}"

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
  write_devices_conf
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
    load_devices_conf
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
  load_devices_conf || { echo "No $DEVICES_CONF yet : run fan-setup first"; return 1; }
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
  write_devices_conf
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
  echo "Suggested zones (the fewest fans that give at least 3/4 of the best cooling) :"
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
    printf '  %-18s fans = %-8s (%s °C ; the best was %s °C with %s)\n' "${MAP_COLUMNS[$COLUMN]:0:18}" "$CHOSEN" "$CHOSEN_VALUE" "$BEST" "$BEST_SET"
  done
  echo ""
  echo "Exhaust and the CPUs are there to show what a set costs elsewhere. Readings change slowly on"
  echo "spinning drives, so a longer step (fan-test map step 15) gives clearer numbers for them."
}

# --- starting from a profile, or from nothing ------------------------------------------------------
# The first run offers a profile made on the same model. When there is none, it says how to build one :
# by hand (PROFILE-GUIDE.md), or with an AI assistant fed by "fan-setup --ai-prompt"

function this_server_model() {
  read_trimmed "$EXTRA_DEVICES_SYS_ROOT/class/dmi/id/product_name"
}

# How many fans the iDRAC reports, counted the way the controller counts them : 0 when it can't be asked
function count_idrac_fans() {
  map_ipmitool sdr type fan 2>/dev/null | grep -c 'RPM' || true
}

# The profiles made on MODEL with FANS fans (or not saying how many), one name per line, saved ones first
function matching_profiles() {
  local -r MODEL="$1" FANS="$2"
  [ -n "$MODEL" ] || return 0
  local DIRECTORY FILE NAME PROFILE_MODEL PROFILE_FANS NAMES_SEEN=" "
  for DIRECTORY in "$PROFILES_SAVED" "$PROFILES_SHIPPED"; do
    for FILE in "$DIRECTORY"/*.conf; do
      [ -f "$FILE" ] || continue
      NAME=$(basename "$FILE" .conf)
      [[ "$NAMES_SEEN" == *" $NAME "* ]] && continue
      NAMES_SEEN+="$NAME "
      PROFILE_MODEL=$(read_profile "$FILE" | sed -n 's/^server|model|//p')
      PROFILE_FANS=$(read_profile "$FILE" | sed -n 's/^server|fans|//p')
      [ "${PROFILE_MODEL,,}" == "${MODEL,,}" ] || continue
      [ -z "$PROFILE_FANS" ] || [ "$FANS" == 0 ] || [ "$PROFILE_FANS" == "$FANS" ] || continue
      echo "$NAME"
    done
  done
}

function print_how_to_build_a_profile() {
  cat <<'HOW'
Without a profile, every enabled device drives every fan. That is safe : a profile's fan zones only let
the server run quieter, by raising just the fans in front of what is warm. Two ways to build one, both
in PROFILE-GUIDE.md :

  With an AI assistant
    docker exec <container> fan-setup --ai-prompt
    prints one block to paste into any AI chat : what a profile is, and this server's fans, sensors
    and devices (no serial numbers). The assistant asks what it can't see, then writes the profile.

  By hand
    1. Which side is fan 1 :  docker exec <container> fan-test on fan 1 +40 for 3   (listen, or watch the iDRAC)
    2. Where the drives are : docker exec <container> fan-setup --list   (BAY column), then blink a
                              middle drive from the iDRAC to learn the bay order
    3. Where the cards are :  bash tools/map-server.sh on the host (from the repository), and the
                              diagram under the lid
    4. Which fans cool what : docker exec -d <container> fan-test map   (about 4 hours, unattended)
    5. Write [zone] sections in devices.conf, then : docker exec <container> fan-setup --save-profile <name>

  Check the result any time with : docker exec <container> fan-setup --check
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
    LAYOUT=$(read_profile "$FILE" | sed -n 's/^server|layout|//p')
    ZONES=$(read_profile "$FILE" | cut -d'|' -f1 | grep '^zone ' | sort -u | wc -l)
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

# "fan-setup --ai-prompt" : the prompt in profiles/AI-PROMPT.md, then this server's facts, with no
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
  echo "Devices this container reads (NOW is the temperature now, PUBLISHED the limit the device gives):"
  print_discovered_devices --without-ids
  local KEY GROUP
  echo ""
  echo "Container settings now:"
  for KEY in $PROFILE_SETTINGS MONITORING_ONLY_MODE; do
    [ -n "${!KEY:-}" ] && echo "  $KEY=${!KEY}"
  done
  if load_devices_conf 2> /dev/null; then
    echo ""
    echo "Groups now:"
    for GROUP in $EXTRA_DEVICE_GROUPS; do
      [ -n "${EXTRA_GROUP_START[$GROUP]:-}" ] || continue
      echo "  $GROUP: enabled ${EXTRA_GROUP_ENABLED[$GROUP]:-no}, start ${EXTRA_GROUP_START[$GROUP]}°C, critical ${EXTRA_GROUP_CRITICAL[$GROUP]:-}°C"
    done
    if (( ${#EXTRA_ZONE_NAMES[@]} > 0 )); then
      echo ""
      echo "Fan zones now:"
      write_fan_zones_section | sed -n '/^\[zone /,$p' | sed '/^$/d; s/^/  /'
    fi
  fi
  local LATEST_MAP=""
  for KEY in "$MAP_DIRECTORY"/fan-map-*.txt; do
    [ -f "$KEY" ] && LATEST_MAP=$KEY
  done
  if [ -n "$LATEST_MAP" ]; then
    echo ""
    echo "Latest fan map ($(basename "$LATEST_MAP")):"
    sed 's/^/  /' "$LATEST_MAP"
  else
    echo ""
    echo "No fan map yet."
  fi
}

# --- fan-setup --check ----------------------------------------------------------------------------
# Reads everything this fork depends on and says, line by line, whether it is right. Changes nothing

function check_line() {
  printf "  %-4s %s\n" "$1" "$2"
}

function check_setup() {
  local PROBLEMS=0 MODEL FANS AGE GROUP ID PRESENT ENABLED MISSING BAYS=0 NOW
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
  else check_line "!!" "EXTRA_DEVICES is not true : the controller ignores devices.conf, zones and tests"; PROBLEMS=$(( PROBLEMS + 1 )); fi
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

  if ! load_devices_conf 2> /dev/null; then
    check_line "!!" "no $DEVICES_CONF yet : run fan-setup"
    PROBLEMS=$(( PROBLEMS + 1 ))
  else
    for GROUP in $EXTRA_DEVICE_GROUPS; do
      PRESENT=0; MISSING=""
      for ID in "${EXTRA_DEVICE_IDS[@]}"; do
        [ "${EXTRA_DEVICE_GROUP[$ID]}" == "$GROUP" ] || continue
        if [ "${EXTRA_DEVICE_STATUS[$ID]:-present}" == present ]; then
          PRESENT=$(( PRESENT + 1 ))
          [ -n "${EXTRA_DEVICE_BAY[$ID]:-}" ] && BAYS=$(( BAYS + 1 ))
        else
          MISSING+="${MISSING:+, }${EXTRA_DEVICE_NAME[$ID]%% (*}"
        fi
      done
      (( PRESENT > 0 )) || [ -n "$MISSING" ] || continue
      ENABLED=${EXTRA_GROUP_ENABLED[$GROUP]:-no}
      if [ "$ENABLED" == yes ]; then
        check_line OK "$(extra_device_group_title "$GROUP"): $PRESENT found, drive the fans from ${EXTRA_GROUP_START[$GROUP]}°C, critical ${EXTRA_GROUP_CRITICAL[$GROUP]}°C"
      else
        check_line "--" "$(extra_device_group_title "$GROUP"): $PRESENT found, watched only (enable them with fan-setup)"
      fi
      if [ -n "$MISSING" ]; then
        check_line "!!" "  missing: $MISSING : a missing enabled device raises the fans ; fan-setup --rescan marks it, or delete its section"
        PROBLEMS=$(( PROBLEMS + 1 ))
      fi
    done
    if (( BAYS > 0 )); then check_line OK "$BAYS drives report their bay"
    else check_line "--" "no drive reports a bay : zones can still name drives with devices ="; fi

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
  if (( ${#MATCHES[@]} > 0 )); then check_line "--" "profiles for this model: ${MATCHES[*]} (fan-setup --load-profile <name>)"
  else check_line "--" "no profile for this model yet : see fan-setup --ai-prompt and PROFILE-GUIDE.md"; fi

  echo ""
  if (( PROBLEMS == 0 )); then
    echo "No problems found. To check that single fans can be set : fan-setup --check fans"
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
  load_devices_conf || { echo "No $DEVICES_CONF yet : run fan-setup first"; return 1; }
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
  write_devices_conf || return 1
  sleep "$CHECK_FANS_WAIT_SECONDS"
  read -r -a AFTER <<< "$(read_fan_rpms)"
  load_devices_conf
  FAN_TEST_ENABLED=no
  write_devices_conf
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

# Run as "fan-test", this script is "fan-setup --test"
[ "${0##*/}" == fan-test ] && set -- --test "$@"

case "${1:-}" in
  --test)
    shift
    fan_test "$@"
    exit
    ;;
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
  --check)
    if [ "${2:-}" == fans ]; then check_fans; else check_setup; fi
    exit
    ;;
  --ai-prompt)
    print_ai_prompt
    exit
    ;;
  "") ;;
  *)
    echo "Usage: fan-setup [--list | --rescan | --check [fans] | --profiles | --save-profile <name> | --load-profile <name or file> | --ai-prompt | --test ...]"
    exit 2
    ;;
esac

echo "Devices this container can read:"
print_discovered_devices
echo ""
rescan_extra_devices | sed 's/^/  /'
load_devices_conf
# Before the group questions, so they show the limits a profile brings
offer_a_profile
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
echo "Check the whole setup with: fan-setup --check"
