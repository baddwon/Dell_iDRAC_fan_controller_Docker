#!/bin/bash

# SPDX-FileCopyrightText: 2020-2026 Tigerblue77 and the Dell iDRAC fan controller Docker image contributors
# SPDX-License-Identifier: AGPL-3.0-only

# Extra devices (extra_devices.sh, fan-setup.sh) : discovery from /sys and Unraid, the config files
# (server.conf, groups.conf, fans.conf, devices.list, test.state) and their rescans, devices placed on the CPU fan curve, the hysteresis, the missing-device escalation, and the
# kill switch that leaves the controller exactly as it was. Every path read is under the case's own
# temporary directory (see setup_test_context).

# shellcheck source=../../extra_devices.sh
source "$REPO_ROOT/extra_devices.sh"

# --- fixtures : the R730XD this was written for -----------------------------------------------------

# Usage : make_hwmon $N $NAME $DEVICE_DIRECTORY "$MILLIDEGREES[:$CRIT[:$MAX]]"
function make_hwmon() {
  local -r DIRECTORY="$EXTRA_DEVICES_SYS_ROOT/class/hwmon/hwmon$1"
  mkdir -p "$DIRECTORY" "$3"
  echo "$2" > "$DIRECTORY/name"
  ln -sfn "$3" "$DIRECTORY/device"
  local INPUT CRITICAL MAXIMUM
  IFS=: read -r INPUT CRITICAL MAXIMUM <<< "$4"
  echo "$INPUT" > "$DIRECTORY/temp1_input"
  [ -n "$CRITICAL" ] && echo "$CRITICAL" > "$DIRECTORY/temp1_crit"
  [ -n "$MAXIMUM" ] && echo "$MAXIMUM" > "$DIRECTORY/temp1_max"
}

# Usage : make_nvme $N $SERIAL $MILLIDEGREES
function make_nvme() {
  local -r CONTROLLER="$EXTRA_DEVICES_SYS_ROOT/devices/pci0000:80/0000:82:0$1.0/nvme/nvme$1"
  mkdir -p "$CONTROLLER" "$EXTRA_DEVICES_SYS_ROOT/class/nvme"
  echo "$2" > "$CONTROLLER/serial"
  echo "INTEL SSDPE2KX020T8                     " > "$CONTROLLER/model"
  ln -sfn "$CONTROLLER" "$EXTRA_DEVICES_SYS_ROOT/class/nvme/nvme$1"
  make_hwmon "$1" nvme "$CONTROLLER" "$3:79850:69850"
}

function make_pci_card() {
  local -r DEVICE="$EXTRA_DEVICES_SYS_ROOT/devices/pci0000:80/$2"
  mkdir -p "$DEVICE" "$EXTRA_DEVICES_SYS_ROOT/bus/pci/devices"
  echo "$3" > "$DEVICE/class"
  ln -sfn "$DEVICE" "$EXTRA_DEVICES_SYS_ROOT/bus/pci/devices/$2"
  make_hwmon "$1" "$4" "$DEVICE" "$5"
}

# Usage : make_block sdX $SERIAL
function make_block() {
  mkdir -p "$EXTRA_DEVICES_SYS_ROOT/block/$1/device"
  printf '\x00\x80\x00\x14      %s' "$2" > "$EXTRA_DEVICES_SYS_ROOT/block/$1/device/vpd_pg80"
}

# Usage : put_in_bay sdX $BAY : the drive moved behind a SAS controller that numbers its bays, as the
# R730xd's HBA330 does without a backplane enclosure
function put_in_bay() {
  local -r BLOCK="$EXTRA_DEVICES_SYS_ROOT/block/$1"
  local -r END_DEVICE="end_device-0:$2"
  local -r DEVICE="$EXTRA_DEVICES_SYS_ROOT/devices/pci0000:00/0000:03:00.0/host0/port-0:$2/$END_DEVICE/target0:0:$2/0:0:$2:0"
  mkdir -p "$DEVICE" "$EXTRA_DEVICES_SYS_ROOT/class/sas_device/$END_DEVICE"
  mv "$BLOCK/device/vpd_pg80" "$DEVICE/"
  rm -rf "$BLOCK/device"
  ln -s "$DEVICE" "$BLOCK/device"
  echo "$2" > "$EXTRA_DEVICES_SYS_ROOT/class/sas_device/$END_DEVICE/bay_identifier"
}

# Usage : given_unraid_disks "name|id|temp"...
function given_unraid_disks() {
  mkdir -p "$UNRAID_EMHTTP/smart"
  : > "$UNRAID_EMHTTP/disks.ini"
  local SPEC NAME ID TEMPERATURE
  for SPEC in "$@"; do
    IFS='|' read -r NAME ID TEMPERATURE <<< "$SPEC"
    printf '["%s"]\nidx="0"\nname="%s"\nid="%s"\ntemp="%s"\n' "$NAME" "$NAME" "$ID" "$TEMPERATURE" >> "$UNRAID_EMHTTP/disks.ini"
  done
}

function given_the_r730xd() {
  make_nvme 0 TESTNVME0000000001 41850
  make_nvme 1 TESTNVME0000000002 45850
  make_pci_card 2 0000:84:00.0 0x030000 i915 49000
  make_pci_card 3 0000:00:1f.2 0x010601 ahci 30000
  make_block sdh TESTHDD1
  make_block sdl TESTSAS2
  make_block sdm TESTSAS1
  given_unraid_disks \
    "parity|ST12000NM001G-2MV103_TESTHDD1|22" \
    "disk1|ST12000NM001G-2MV103_TESTHDD2|*" \
    "disk7||*" \
    "cache|INTEL_SSDPE2KX020T8_TESTNVME0000000002|46" \
    "cache2|INTEL_SSDPE2KX020T8_TESTNVME0000000001|42" \
    "flex1|ST600MM0006_TESTSAS1_35000c5007ed96637|45" \
    "flex2|ST600MM0006_TESTSAS2_35000c5005f936cdf|41" \
    "flash|SanDisk_Cruzer_Fit_4C53-0:0|*"
  printf 'Current Drive Temperature:     45 C\nDrive Trip Temperature:        60 C\n' > "$UNRAID_EMHTTP/smart/flex1"
  printf 'Current Drive Temperature:     41 C\nDrive Trip Temperature:        60 C\n' > "$UNRAID_EMHTTP/smart/flex2"
}

# The R730XD's curve : ramp from 40°C, Dell above 70°C
function given_the_cpu_scale() {
  CPU_TEMPERATURE_THRESHOLD_TO_START_LINE_INTERPOLATION=40
  CPU_TEMPERATURE_THRESHOLD=70
}

function given_the_flex_bay_enabled() {
  export EXTRA_DEVICES=true
  given_the_r730xd
  rescan_extra_devices > /dev/null
  set_group_line hdd "yes 35 55"
  write_groups_conf
  load_fan_config
}

FAKE_NOW=1000000
function extra_devices_now() { echo "$FAKE_NOW"; }

# --- discovery ------------------------------------------------------------------------------------

function test_discovery_finds_every_device_once_and_by_serial() {
  given_the_r730xd
  local -r FOUND=$(discover_extra_devices)

  assert_contains "$FOUND" "serial:TESTNVME0000000002|nvme|cache|INTEL SSDPE2KX020T8|hwmon|79||45" "an NVMe pool : hwmon reading, Unraid name"
  assert_contains "$FOUND" "pci:0000:84:00.0|gpu|i915 (0000:84:00.0)|i915|hwmon|||49"
  assert_contains "$FOUND" "serial:TESTSAS1|hdd|flex1|ST600MM0006|unraid|60||45" "a SAS drive and its trip temperature"
  assert_contains "$FOUND" "serial:TESTHDD2|hdd|disk1|ST12000NM001G-2MV103|" "a drive sysfs does not name is still found, its serial read out of Unraid's id"
  assert_contains "$FOUND" "|spun down"
  assert_not_contains "$FOUND" "flash"
  assert_not_contains "$FOUND" "disk7" "an empty slot is not a device"
  assert_not_contains "$FOUND" "ahci" "a storage controller is not a card to cool for"
  assert_equals "1" "$(grep -c TESTNVME0000000002 <<< "$FOUND")" "the NVMe pool is listed once, not twice"
}

function test_discovery_without_unraid_still_finds_the_cards() {
  make_nvme 0 TESTNVME0000000001 41850
  local -r FOUND=$(discover_extra_devices)
  assert_contains "$FOUND" "serial:TESTNVME0000000001|nvme|nvme0|"
  assert_not_contains "$FOUND" "|hdd|"
}

# --- the config files -----------------------------------------------------------------------------

function test_the_first_scan_writes_every_group_disabled_with_the_worst_limit() {
  given_the_r730xd
  rescan_extra_devices > /dev/null
  load_fan_config

  assert_equals "no no no no" "${EXTRA_GROUP_ENABLED[hdd]} ${EXTRA_GROUP_ENABLED[nvme]} ${EXTRA_GROUP_ENABLED[gpu]} ${EXTRA_GROUP_ENABLED[other]}"
  assert_equals "55 35" "${EXTRA_GROUP_CRITICAL[hdd]} ${EXTRA_GROUP_START[hdd]}" \
    "the SATA drives publish nothing, so the 55°C default is lower than the SAS drives' 60°C"
  assert_equals "79 54" "${EXTRA_GROUP_CRITICAL[nvme]} ${EXTRA_GROUP_START[nvme]}" "every NVMe drive publishes 79°C, so 79°C it is"
  assert_contains "$(cat "$GROUPS_CONF")" "hdd   = no   35  55"
  assert_contains "$(grep flex1 "$DEVICES_LIST")" "| hdd   | hdd      |"
  assert_contains "$(grep flex1 "$DEVICES_LIST")" "| serial:TESTSAS1"
  assert_contains "$(grep '^cache ' "$DEVICES_LIST")" "| 0000:82:01.0 |" "a card's CPU port is recorded"
  assert_command_succeeds "every file is there" test -r "$SERVER_CONF" -a -r "$FANS_CONF"
}

function test_a_rescan_keeps_what_the_user_set_adds_new_devices_and_marks_missing_ones() {
  given_the_r730xd
  rescan_extra_devices > /dev/null
  sed -i 's/= no /= yes/' "$GROUPS_CONF"
  sed -i '/flex1 /s/| present |                  |/| present | critical=50      |/' "$DEVICES_LIST"
  load_fan_config
  assert_equals "50" "${EXTRA_DEVICE_CRITICAL[serial:TESTSAS1]}" "the own column is read"

  given_unraid_disks "parity|ST12000NM001G-2MV103_TESTHDD1|22" "disk1|ST12000NM001G-2MV103_TESTHDD2|*" "flex1|ST600MM0006_TESTSAS1_x|45" "newdisk|WDC_WD40EFRX-68N_WD-NEW123|30"
  local -r CHANGES=$(rescan_extra_devices)
  load_fan_config

  assert_contains "$CHANGES" "added   serial:WD-NEW123 (newdisk, hdd)"
  assert_contains "$CHANGES" "missing serial:TESTSAS2"
  assert_equals "yes" "${EXTRA_GROUP_ENABLED[hdd]}" "a group the user enabled stays enabled"
  assert_equals "50" "${EXTRA_DEVICE_CRITICAL[serial:TESTSAS1]}" "a limit the user set is kept"
  assert_equals "missing" "${EXTRA_DEVICE_STATUS[serial:TESTSAS2]}" "a removed drive is kept, marked missing"
  assert_equals "yes|35|55" "$(extra_device_settings serial:WD-NEW123)" "a new drive follows its group"
}

function test_a_new_device_joins_the_group_whose_model_it_matches() {
  given_the_r730xd
  rescan_extra_devices > /dev/null
  load_fan_config
  set_group_line flexbay "yes 38 50 : model ST600*"
  write_groups_conf
  given_unraid_disks "flex13|ST600MM0006_TESTSAS3|40"

  assert_contains "$(rescan_extra_devices)" "added   serial:TESTSAS3 (flex13, flexbay)"
  load_fan_config
  assert_equals "yes|38|50" "$(extra_device_settings serial:TESTSAS3)"
  assert_equals "hdd" "${EXTRA_DEVICE_GROUP[serial:TESTSAS1]}" "a device already listed is never moved by a rescan"
}

function test_the_config_files_read_comments_spaces_and_notes() {
  mkdir -p "$FAN_CONFIG_DIRECTORY"
  printf '# comment\n\n[groups]\nhdd = yes   30 50   # trailing note\n  array2=no 35 45 : model  ST12*\n' > "$GROUPS_CONF"
  printf '[zones]\nrear = fans 1 2 : bias 10  # the flex bay\nfront = fan 3\n' > "$FANS_CONF"
  printf '[server]\nmodel = PowerEdge R730xd\n[slots]\nslot 6 = 0000:00:02.2 0000:00:02.3  # riser 3\n[zones]\nrear = bays 12 13, slot 6, cpu 1, cache\n' > "$SERVER_CONF"
  printf '# name | type | group | bay | port | limit | status | own | id | model | source\nmy drive | hdd | array2 | 4 | | | present | start=30 | serial:ABC | ST12 | unraid\n' > "$DEVICES_LIST"
  load_fan_config

  assert_equals "yes 30 50" "${EXTRA_GROUP_ENABLED[hdd]} ${EXTRA_GROUP_START[hdd]} ${EXTRA_GROUP_CRITICAL[hdd]}"
  assert_equals "trailing note" "${EXTRA_GROUP_NOTE[hdd]}"
  assert_equals "ST12*" "${EXTRA_GROUP_MODEL[array2]}"
  assert_equals "my drive" "${EXTRA_DEVICE_NAME[serial:ABC]}"
  assert_equals "no|30|45" "$(extra_device_settings serial:ABC)" "its own start, the rest from its group"
  assert_equals "1 2|10|3" "${EXTRA_ZONE_FANS[rear]}|${EXTRA_ZONE_BIAS[rear]}|${EXTRA_ZONE_FANS[front]}"
  assert_equals "12 13|6|1|cache" "${EXTRA_ZONE_BAYS[rear]}|${EXTRA_ZONE_SLOTS[rear]}|${EXTRA_ZONE_CPUS[rear]}|${EXTRA_ZONE_DEVICES[rear]}"
  assert_equals "0000:00:02.2 0000:00:02.3|riser 3" "${SERVER_SLOT_PORTS[6]}|${SERVER_SLOT_NOTE[6]}"
  EXTRA_DEVICE_PORT["pci:0000:08:00.0"]=0000:00:02.3
  assert_equals "slot 6" "$(device_place pci:0000:08:00.0)" "a device with no bay is placed by its port's slot"
}

function test_a_line_that_makes_no_sense_is_left_out_and_named() {
  mkdir -p "$FAN_CONFIG_DIRECTORY"
  printf '[groups]\nhdd = maybe 30 50\nnvme = yes 60 50\ngpu = yes 70 90\n' > "$GROUPS_CONF"
  printf '[zones]\nrear = fans one\n' > "$FANS_CONF"
  printf 'my drive | hdd | hdd | | | | present | start=hot | serial:ABC | ST12 | unraid\n' > "$DEVICES_LIST"
  load_fan_config

  assert_equals "gpu" "${EXTRA_GROUP_NAMES[*]}"
  assert_contains "$FAN_CONFIG_PROBLEMS" "groups.conf hdd: the first word must be yes or no"
  assert_contains "$FAN_CONFIG_PROBLEMS" "groups.conf nvme: start (60°C) must be below critical (50°C)"
  assert_contains "$FAN_CONFIG_PROBLEMS" "fans.conf rear: fans must be numbers"
  assert_contains "$FAN_CONFIG_PROBLEMS" "devices.list my drive: \"start=hot\""
  assert_equals "no||" "$(extra_device_settings serial:ABC)" "a device whose group is gone is only watched"
}

function test_the_files_are_read_again_only_when_one_changes() {
  given_the_flex_bay_enabled
  local -r SIGNATURE=$FAN_CONFIG_LOADED_SIGNATURE
  EXTRA_GROUP_START[hdd]=99
  refresh_extra_devices
  assert_equals "99" "${EXTRA_GROUP_START[hdd]}" "nothing changed on disk : the loaded values are kept"
  touch -d "@$(( $(date +%s) + 5 ))" "$GROUPS_CONF"
  refresh_extra_devices
  assert_equals "35" "${EXTRA_GROUP_START[hdd]}" "groups.conf changed : read again"
  assert_not_equals "$SIGNATURE" "$FAN_CONFIG_LOADED_SIGNATURE"
}

function test_an_old_devices_conf_is_converted_once_and_kept() {
  given_the_r730xd
  mkdir -p "$FAN_CONFIG_DIRECTORY"
  cat > "$DEVICES_CONF" <<'OLD'
[group hdd]
enabled  = yes
start    = 40
critical = 55

[group gpu]
enabled  = no
start    = 60
critical = 90

[device serial:TESTSAS1]
name     = flex1
group    = hdd
model    = ST600MM0006
source   = unraid
enabled  = group
critical = 50
published_critical = 60
status   = present
bay      = 13

[device pci:0000:84:00.0]
name     = i915 (0000:84:00.0)
group    = gpu
model    = i915
source   = hwmon
enabled  = group
status   = present

[zone rear-left]
fans    = 1 2
bays    = 12 13
devices = cache cache2
bias    = 10

[test]
enabled = no
ends    = 123
OLD
  local -r OUTPUT=$(convert_devices_conf)
  load_fan_config

  assert_contains "$OUTPUT" "Converted $DEVICES_CONF"
  assert_command_succeeds "the old file is kept" test -r "$DEVICES_CONF.converted"
  assert_command_fails "and moved out of the way" test -e "$DEVICES_CONF"
  assert_equals "yes 40 55" "${EXTRA_GROUP_ENABLED[hdd]} ${EXTRA_GROUP_START[hdd]} ${EXTRA_GROUP_CRITICAL[hdd]}"
  assert_equals "yes|40|50" "$(extra_device_settings serial:TESTSAS1)" "the device keeps its own critical"
  assert_equals "13|60" "${EXTRA_DEVICE_BAY[serial:TESTSAS1]}|${EXTRA_DEVICE_PUBLISHED_CRITICAL[serial:TESTSAS1]}"
  assert_equals "0000:84:00.0" "${EXTRA_DEVICE_PORT[pci:0000:84:00.0]}" "the port comes from discovery"
  assert_equals "12 13|cache cache2|1 2|10" "${EXTRA_ZONE_BAYS[rear-left]}|${EXTRA_ZONE_DEVICES[rear-left]}|${EXTRA_ZONE_FANS[rear-left]}|${EXTRA_ZONE_BIAS[rear-left]}"
  assert_equals "nvme other" "$(printf '%s\n' "${EXTRA_GROUP_NAMES[@]}" | grep -e nvme -e other | tr '\n' ' ' | sed 's/ $//')" "the type groups it lacked are added"
  assert_empty "$(convert_devices_conf)" "only once"
}

# --- the curve ------------------------------------------------------------------------------------

function test_a_hot_device_is_placed_on_the_cpu_scale_and_drives_the_curve() {
  given_the_cpu_scale
  given_the_flex_bay_enabled
  refresh_extra_devices

  # flex1 at 45°C on a 35 -> 55°C range is half way, so half way along 40 -> 70°C : 55°C
  compute_temperature_for_the_fan_curve 33
  assert_equals "55" "$TEMPERATURE_FOR_THE_FAN_CURVE"
  assert_equals "flex1 45°C" "$EXTRA_DEVICES_DRIVING"

  compute_temperature_for_the_fan_curve 60
  assert_equals "60" "$TEMPERATURE_FOR_THE_FAN_CURVE" "a hotter CPU keeps the last word"
  assert_empty "$EXTRA_DEVICES_DRIVING"
}

function test_the_table_shows_the_hottest_device_of_each_group() {
  given_the_cpu_scale
  given_the_flex_bay_enabled
  build_extra_devices_table_heading
  refresh_extra_devices

  # Every group with devices gets a column, enabled or not : they are temperatures, like Inlet
  assert_equals "hdd nvme gpu " "$EXTRA_DEVICES_TABLE_GROUPS" "no column for a group without devices"
  assert_contains "$EXTRA_DEVICES_TABLE_HEADING" "HDD"
  assert_contains "$EXTRA_DEVICES_TABLE_HEADING" "NVMe"
  assert_contains "$EXTRA_DEVICES_TABLE_HEADING" "GPU"
  assert_contains "$EXTRA_DEVICES_TABLE_CELLS" "flex1  45°C" "flex1 is the hottest drive"
  assert_contains "$EXTRA_DEVICES_TABLE_CELLS" "cache  45°C" "the NVMe group is shown though it is not enabled"
  assert_contains "$EXTRA_DEVICES_TABLE_CELLS" "i915  49°C" "a GPU is named without its PCI address"
  # Each cell is as wide as its heading, so the columns stay aligned (°C counted as two columns)
  local -r CELLS_WITHOUT_DEGREES="${EXTRA_DEVICES_TABLE_CELLS//°/x}"
  assert_equals "${#EXTRA_DEVICES_TABLE_HEADING}" "${#CELLS_WITHOUT_DEGREES}"
}

function test_a_group_that_is_all_spun_down_says_so() {
  export EXTRA_DEVICES=true
  given_unraid_disks "disk1|ST12000NM001G-2MV103_TESTHDD2|*" "disk2|ST12000NM001G-2MV103_ZLW2KJAV|*"
  rescan_extra_devices > /dev/null
  build_extra_devices_table_heading
  refresh_extra_devices
  assert_contains "$EXTRA_DEVICES_TABLE_CELLS" "spun down"
}

function test_a_device_at_its_critical_temperature_is_overheating() {
  given_the_cpu_scale
  given_the_flex_bay_enabled
  given_unraid_disks "parity|ST12000NM001G-2MV103_TESTHDD1|22" "flex1|ST600MM0006_TESTSAS1_x|56" "flex2|ST600MM0006_TESTSAS2_x|41"
  refresh_extra_devices
  OVERHEATING_CPUS_AND_TEMPERATURES=()

  assert_command_succeeds "56°C is over 55°C" is_any_extra_device_overheating
  assert_contains "${OVERHEATING_CPUS_AND_TEMPERATURES[*]}" "flex1 56"
}

function test_a_fall_waits_then_steps_down_and_a_rise_is_immediate() {
  given_the_cpu_scale
  given_the_flex_bay_enabled
  refresh_extra_devices
  compute_temperature_for_the_fan_curve 33
  assert_equals "55" "$TEMPERATURE_FOR_THE_FAN_CURVE"

  given_unraid_disks "parity|ST12000NM001G-2MV103_TESTHDD1|22" "flex1|ST600MM0006_TESTSAS1_x|37" "flex2|ST600MM0006_TESTSAS2_x|37"
  refresh_extra_devices
  compute_temperature_for_the_fan_curve 33
  assert_equals "55" "$TEMPERATURE_FOR_THE_FAN_CURVE" "a fall is not followed at once"
  FAKE_NOW=$((FAKE_NOW + 299))
  compute_temperature_for_the_fan_curve 33
  assert_equals "55" "$TEMPERATURE_FOR_THE_FAN_CURVE" "nor before five minutes"
  FAKE_NOW=$((FAKE_NOW + 1))
  compute_temperature_for_the_fan_curve 33
  assert_equals "52" "$TEMPERATURE_FOR_THE_FAN_CURVE" "then one 3°C step"
  FAKE_NOW=$((FAKE_NOW + 300))
  compute_temperature_for_the_fan_curve 33
  assert_equals "49" "$TEMPERATURE_FOR_THE_FAN_CURVE" "and another five minutes later"

  given_unraid_disks "parity|ST12000NM001G-2MV103_TESTHDD1|22" "flex1|ST600MM0006_TESTSAS1_x|45" "flex2|ST600MM0006_TESTSAS2_x|41"
  refresh_extra_devices
  compute_temperature_for_the_fan_curve 33
  assert_equals "55" "$TEMPERATURE_FOR_THE_FAN_CURVE" "a rise is followed at once"
}

function test_a_missing_device_raises_the_fans_ten_percent_per_check_up_to_100() {
  given_the_cpu_scale
  given_the_flex_bay_enabled
  given_unraid_disks "parity|ST12000NM001G-2MV103_TESTHDD1|22" "flex1|ST600MM0006_TESTSAS1_x|40"
  refresh_extra_devices

  compute_fan_speed_with_missing_device_escalation 50
  assert_equals "60" "$FAN_SPEED_WITH_ESCALATION"
  compute_fan_speed_with_missing_device_escalation 50
  assert_equals "70" "$FAN_SPEED_WITH_ESCALATION"
  local I
  for I in 1 2 3 4 5 6; do compute_fan_speed_with_missing_device_escalation 50; done
  assert_equals "100" "$FAN_SPEED_WITH_ESCALATION" "never above 100%"

  given_the_r730xd
  refresh_extra_devices
  compute_fan_speed_with_missing_device_escalation 50
  assert_equals "50" "$FAN_SPEED_WITH_ESCALATION" "back to the curve once it reads again"
}

function test_stale_unraid_readings_count_as_missing() {
  given_the_cpu_scale
  given_the_flex_bay_enabled
  touch -d "@$((FAKE_NOW - 3600))" "$UNRAID_EMHTTP/disks.ini"
  refresh_extra_devices
  assert_contains "${EXTRA_DEVICES_MISSING[*]}" "flex1"
}

function test_spun_down_drives_are_cool_not_missing() {
  given_the_cpu_scale
  given_the_flex_bay_enabled
  given_unraid_disks "parity|ST12000NM001G-2MV103_TESTHDD1|*" "disk1|ST12000NM001G-2MV103_TESTHDD2|*" "flex1|ST600MM0006_TESTSAS1_x|*" "flex2|ST600MM0006_TESTSAS2_x|*"
  refresh_extra_devices
  assert_equals "0" "${#EXTRA_DEVICES_MISSING[@]}"
  compute_temperature_for_the_fan_curve 33
  assert_equals "33" "$TEMPERATURE_FOR_THE_FAN_CURVE"
}

function test_the_kill_switch_leaves_everything_to_the_cpus() {
  given_the_cpu_scale
  given_the_flex_bay_enabled
  export EXTRA_DEVICES=false
  refresh_extra_devices
  compute_temperature_for_the_fan_curve 33
  compute_fan_speed_with_missing_device_escalation 50
  OVERHEATING_CPUS_AND_TEMPERATURES=()

  assert_equals "33" "$TEMPERATURE_FOR_THE_FAN_CURVE"
  assert_equals "50" "$FAN_SPEED_WITH_ESCALATION"
  assert_command_fails "nothing can overheat that is not read" is_any_extra_device_overheating
}

# --- the whole controller -------------------------------------------------------------------------

function given_the_controller_runs_on_the_r730xd() {
  provide_a_host_serial_to_the_controller "5N7XXX2"
  simulate_server "PowerEdge R730xd" --cpus 2 --cpu-temperatures "33 33"
  export MOCK_IPMITOOL_FRU_OUTPUT
  MOCK_IPMITOOL_FRU_OUTPUT=$(make_fru_output --model "PowerEdge R730xd" --serial "5N7XXX2")
  export FAN_SPEED=50 HIGH_FAN_SPEED=75 CPU_TEMPERATURE_THRESHOLD_TO_START_LINE_INTERPOLATION=40 CPU_TEMPERATURE_THRESHOLD=70
}

function test_the_controller_runs_the_curve_on_a_hot_flex_bay() {
  given_the_controller_runs_on_the_r730xd
  given_the_cpu_scale
  given_the_flex_bay_enabled

  local -r OUTPUT=$(run_controller)

  # 45°C counts as 55°C, which the 40 -> 70°C, 50 -> 75% curve puts at 62%
  assert_contains "$OUTPUT" "Extra devices: Enabled"
  assert_contains "$OUTPUT" "  hdd: start 35°C, critical 55°C: "
  assert_contains "$(grep '  hdd: ' <<< "$OUTPUT")" "flex1"
  assert_contains "$OUTPUT" "User interpolated fan profile (62%)"
  assert_not_equals "0" "$(count_ipmitool_calls_matching "$FAN_SPEED_COMMAND 0x3e")" "62% is 0x3e"
}

function test_the_controller_hands_the_fans_to_dell_for_a_critical_device() {
  given_the_controller_runs_on_the_r730xd
  given_the_cpu_scale
  given_the_flex_bay_enabled
  given_unraid_disks "parity|ST12000NM001G-2MV103_TESTHDD1|22" "flex1|ST600MM0006_TESTSAS1_x|56" "flex2|ST600MM0006_TESTSAS2_x|41"

  local -r OUTPUT=$(run_controller)

  assert_contains "$OUTPUT" "flex1 temperature is too high"
  assert_not_equals "0" "$(count_ipmitool_calls_matching "$DELL_DEFAULT_FAN_CONTROL_COMMAND")"
  assert_equals "0" "$(count_ipmitool_calls_matching "$FAN_SPEED_COMMAND")" "no user speed while a device is critical"
}

function test_the_controller_writes_the_config_files_on_first_start() {
  given_the_controller_runs_on_the_r730xd
  export EXTRA_DEVICES=true
  given_the_r730xd

  local -r OUTPUT=$(run_controller)

  assert_contains "$OUTPUT" "first start, discovering devices"
  assert_contains "$OUTPUT" "none enabled yet"
  assert_contains "$(cat "$DEVICES_LIST")" "serial:TESTSAS1"
  assert_contains "$(cat "$GROUPS_CONF")" "hdd   = no "
}

function test_the_controller_refuses_devices_it_cannot_prove_are_its_own() {
  simulate_server "PowerEdge R730xd" --cpus 2 --cpu-temperatures "33 33"
  export EXTRA_DEVICES=true
  given_the_r730xd

  local -r OUTPUT=$(run_controller)

  assert_contains "$OUTPUT" "Extra devices: Disabled, this container could not be shown to run on the server it cools"
  assert_not_equals "0" "$(count_ipmitool_calls_matching "$FAN_SPEED_COMMAND 0x05")" "the CPUs alone, as without the feature"
}

function test_the_controller_is_unchanged_with_the_kill_switch_off() {
  simulate_server "PowerEdge R730xd" --cpus 2 --cpu-temperatures "33 33"
  given_the_r730xd

  local -r OUTPUT=$(run_controller)

  assert_contains "$OUTPUT" "Extra devices: Disabled"
  assert_not_equals "0" "$(count_ipmitool_calls_matching "$FAN_SPEED_COMMAND 0x05")"
  [ -e "$DEVICES_LIST" ] && fail "nothing is written with the switch off"
  return 0
}

# --- FAN_SPEED_BIAS -------------------------------------------------------------------------------

function test_the_bias_is_full_at_fan_speed_and_gone_half_way_up_the_curve() {
  DECIMAL_FAN_SPEED=30 DECIMAL_HIGH_FAN_SPEED=75 LINE_INTERPOLATION_ENABLED=true
  EXTRA_DEVICES_NUMBER_OF_FANS=6 FAN_SPEED_BIAS_ENABLED=true
  FAN_SPEED_BIAS_POINTS=(20 15 10 0 0 0)

  compute_per_fan_speeds 30
  assert_equals "50 45 40 30 30 30" "$EXTRA_DEVICES_FAN_SPEEDS" "full bias at FAN_SPEED"
  compute_per_fan_speeds 41
  assert_equals "51 49 46 41 41 41" "$EXTRA_DEVICES_FAN_SPEEDS" "about half the bias a quarter of the way up"
  compute_per_fan_speeds 53
  assert_equals "53 53 53 53 53 53" "$EXTRA_DEVICES_FAN_SPEEDS" "every fan at one speed past half way"
}

function test_the_bias_never_takes_a_fan_past_100() {
  DECIMAL_FAN_SPEED=90 LINE_INTERPOLATION_ENABLED=false
  EXTRA_DEVICES_NUMBER_OF_FANS=2 FAN_SPEED_BIAS_ENABLED=true
  FAN_SPEED_BIAS_POINTS=(20 0)
  compute_per_fan_speeds 90
  assert_equals "100 90" "$EXTRA_DEVICES_FAN_SPEEDS"
}

function given_six_fans() {
  export MOCK_IPMITOOL_SDR_FAN_OUTPUT
  MOCK_IPMITOOL_SDR_FAN_OUTPUT=$(for I in 1 2 3 4 5 6; do echo "Fan$I RPM        | 3${I}h | ok  |  7.$I | 9360 RPM"; done; echo "Fan Redundancy   | 75h | ok  |  7.1 | Fully Redundant")
}

function test_the_bias_spreads_over_the_split_from_the_chosen_side() {
  compute_fan_speed_bias_points 6 20 left 50
  assert_equals "20 15 10 0 0 0" "${FAN_SPEED_BIAS_POINTS[*]}" "half the fans, half the bias on the inner one"
  compute_fan_speed_bias_points 6 20 right 50
  assert_equals "0 0 0 10 15 20" "${FAN_SPEED_BIAS_POINTS[*]}" "mirrored"
  compute_fan_speed_bias_points 6 20 left 34
  assert_equals "20 10 0 0 0 0" "${FAN_SPEED_BIAS_POINTS[*]}" "a third of 6 fans is 2"
  compute_fan_speed_bias_points 7 20 left 50
  assert_equals "20 17 13 10 0 0 0" "${FAN_SPEED_BIAS_POINTS[*]}" "3.5 fans rounds up to 4"
  compute_fan_speed_bias_points 4 15 left 1
  assert_equals "15 0 0 0" "${FAN_SPEED_BIAS_POINTS[*]}" "never no fan at all"
  compute_fan_speed_bias_points 4 20 left 100
  assert_equals "20 17 13 10" "${FAN_SPEED_BIAS_POINTS[*]}" "every fan"
}

function test_the_controller_raises_the_biased_fans_one_by_one() {
  given_the_controller_runs_on_the_r730xd
  given_the_cpu_scale
  given_six_fans
  export EXTRA_DEVICES=true FAN_SPEED_BIAS=20
  given_the_r730xd

  local -r OUTPUT=$(run_controller)

  # The CPUs at 33°C keep the curve at FAN_SPEED (50%), where the bias is whole
  assert_contains "$OUTPUT" "Fan speed bias: Enabled (left side, 6 fans +20 +15 +10 +0 +0 +0 at 50%, fading out to none at 62%)"
  assert_contains "$OUTPUT" "70/65/60/50/50/50"
  assert_not_equals "0" "$(count_ipmitool_calls_matching "raw 0x30 0x30 0x02 0x00 0x46")" "fan 1 at 70%"
  assert_not_equals "0" "$(count_ipmitool_calls_matching "raw 0x30 0x30 0x02 0x02 0x3c")" "fan 3 at 60%"
  assert_equals "0" "$(count_ipmitool_calls_matching "raw 0x30 0x30 0x02 0x03 ")" "a fan with no bias is left to the broadcast command"
}

function test_the_right_side_raises_the_last_fans() {
  given_the_controller_runs_on_the_r730xd
  given_the_cpu_scale
  given_six_fans
  export EXTRA_DEVICES=true FAN_SPEED_BIAS=20 FAN_SPEED_BIAS_SIDE=right
  given_the_r730xd

  local -r OUTPUT=$(run_controller)

  assert_contains "$OUTPUT" "50/50/50/60/65/70"
  assert_not_equals "0" "$(count_ipmitool_calls_matching "raw 0x30 0x30 0x02 0x05 0x46")" "fan 6 at 70%"
  assert_equals "0" "$(count_ipmitool_calls_matching "raw 0x30 0x30 0x02 0x00 ")" "fan 1 is left alone"
}

function test_a_bias_that_is_not_a_number_stops_the_container() {
  given_the_controller_runs_on_the_r730xd
  given_six_fans
  export EXTRA_DEVICES=true FAN_SPEED_BIAS="20,15,10,0,0,0"
  given_the_r730xd

  local -r OUTPUT=$(run_controller)

  assert_contains "$OUTPUT" "FAN_SPEED_BIAS"
  assert_contains "$OUTPUT" "Invalid configuration"
}

function test_a_side_that_is_not_left_or_right_stops_the_container() {
  given_the_controller_runs_on_the_r730xd
  given_six_fans
  export EXTRA_DEVICES=true FAN_SPEED_BIAS=20 FAN_SPEED_BIAS_SIDE=front
  given_the_r730xd

  local -r OUTPUT=$(run_controller)

  assert_contains "$OUTPUT" "FAN_SPEED_BIAS_SIDE"
  assert_contains "$OUTPUT" "Invalid configuration"
}

function test_the_bias_is_ignored_without_fan_sensors() {
  given_the_controller_runs_on_the_r730xd
  export EXTRA_DEVICES=true FAN_SPEED_BIAS=20
  given_the_r730xd

  local -r OUTPUT=$(run_controller)

  assert_contains "$OUTPUT" "Fan speed bias: Ignored, the iDRAC reports 0 fan RPM sensors"
  assert_equals "0" "$(count_ipmitool_calls_matching "raw 0x30 0x30 0x02 0x00 ")" "no fan is set on its own"
}

function test_the_bias_is_ignored_with_the_kill_switch_off() {
  simulate_server "PowerEdge R730xd" --cpus 2 --cpu-temperatures "33 33"
  export FAN_SPEED_BIAS=20

  local -r OUTPUT=$(run_controller)

  assert_contains "$OUTPUT" "Fan speed bias: Ignored, it needs EXTRA_DEVICES=true"
  assert_equals "0" "$(count_ipmitool_calls_matching "raw 0x30 0x30 0x02 0x00 ")" "no fan is set on its own"
}

# --- server profiles (fan-setup.sh) ----------------------------------------------------------------

function run_fan_setup() {
  PROFILES_SAVED="$TEST_TEMPORARY_DIRECTORY/config/profiles" PROFILES_SHIPPED="$REPO_ROOT/profiles" \
    bash "$REPO_ROOT/fan-setup.sh" "$@" 2>&1
}

function test_the_shipped_profile_loads_its_base_and_prints_its_settings() {
  given_the_r730xd
  rescan_extra_devices > /dev/null

  local -r OUTPUT=$(run_fan_setup load-profile dell/r730xd/12lff-flexbay)
  load_fan_config

  assert_contains "$OUTPUT" "-e FAN_SPEED_BIAS=0" "the zones replace the side bias"
  assert_contains "$OUTPUT" "-e EXTRA_DEVICES=true"
  assert_contains "$OUTPUT" "layout: 12 x 3.5\" front, 2 x 2.5\" rear flex bay"
  assert_contains "$OUTPUT" "  model by: baddwon" "the base's [tested] says it is about the model"
  assert_contains "$OUTPUT" "  layout build: 2 CPUs" "the layout's [tested] says it is about the layout"
  assert_equals "1 2|12 13|6|10" "${EXTRA_ZONE_FANS[rear-left]}|${EXTRA_ZONE_BAYS[rear-left]}|${EXTRA_ZONE_SLOTS[rear-left]}|${EXTRA_ZONE_BIAS[rear-left]}"
  assert_equals "4 5|4|2" "${EXTRA_ZONE_FANS[right-middle]}|${EXTRA_ZONE_SLOTS[right-middle]}|${EXTRA_ZONE_CPUS[right-middle]}"
  assert_equals "3 4 5" "${EXTRA_ZONE_BAYS[front-middle-left]}" "the front columns count down"
  assert_equals "0000:00:02.2 0000:00:02.3" "${SERVER_SLOT_PORTS[6]}" "the slots come from the base"
  assert_contains "${SERVER_FAN_POSITION[1]}" "left wall" "and the fans"
  assert_equals "dell/r730xd/12lff-flexbay|PowerEdge R730xd|6" "${SERVER_SETTING[profile]}|${SERVER_SETTING[model]}|${SERVER_SETTING[fans]}"
  assert_equals "yes 40 55" "${EXTRA_GROUP_ENABLED[hdd]} ${EXTRA_GROUP_START[hdd]} ${EXTRA_GROUP_CRITICAL[hdd]}"
  assert_equals "yes 50 70" "${EXTRA_GROUP_ENABLED[nvme]} ${EXTRA_GROUP_START[nvme]} ${EXTRA_GROUP_CRITICAL[nvme]}"
  assert_contains "$(cat "$DEVICES_LIST")" "serial:TESTSAS1" "the devices are kept"
  assert_equals "$OUTPUT" "$(run_fan_setup load-profile 12lff-flexbay)" "the last part of the name is enough when only one profile has it"
}

function test_a_profile_leaves_the_groups_it_does_not_name() {
  given_the_r730xd
  rescan_extra_devices > /dev/null
  run_fan_setup group array2 yes 30 45 > /dev/null

  run_fan_setup load-profile dell/r730xd/12lff-flexbay > /dev/null
  load_fan_config

  assert_equals "yes 30 45" "${EXTRA_GROUP_ENABLED[array2]} ${EXTRA_GROUP_START[array2]} ${EXTRA_GROUP_CRITICAL[array2]}"
}

function test_a_saved_profile_holds_every_section_but_no_serials() {
  given_the_r730xd
  rescan_extra_devices > /dev/null
  run_fan_setup load-profile dell/r730xd/12lff-flexbay > /dev/null

  local OUTPUT
  OUTPUT=$(FAN_SPEED=30 FAN_SPEED_BIAS=15 run_fan_setup save-profile mine)
  local -r SAVED="$TEST_TEMPORARY_DIRECTORY/config/profiles/mine.conf"

  assert_contains "$OUTPUT" "Saved $SAVED"
  assert_contains "$(cat "$SAVED")" "FAN_SPEED_BIAS"
  assert_contains "$(cat "$SAVED")" "rear-left          = bays 12 13, slot 6"
  assert_contains "$(cat "$SAVED")" "rear-left          = fans 1 2 : bias 10"
  assert_contains "$(cat "$SAVED")" "slot 6 = 0000:00:02.2 0000:00:02.3  # riser 3"
  assert_contains "$(cat "$SAVED")" "hdd   = yes  40  55"
  assert_not_contains "$(cat "$SAVED")" "TESTSAS1"
  assert_not_contains "$(cat "$SAVED")" "base ="
  assert_contains "$(run_fan_setup profiles)" "mine"
  # What was saved loads back
  assert_contains "$(run_fan_setup load-profile mine)" "-e FAN_SPEED_BIAS=15"
}

function test_a_bad_profile_changes_nothing() {
  given_the_r730xd
  rescan_extra_devices > /dev/null
  local -r BEFORE=$(cat "$GROUPS_CONF" "$SERVER_CONF")
  local -r BAD="$TEST_TEMPORARY_DIRECTORY/bad.conf"
  printf '[settings]\nIDRAC_PASSWORD = calvin\n\n[groups]\nhdd = yes 60 50\n[zones]\nrear = slot 9\n[slots]\nslot 2 = 80:03.0\n' > "$BAD"

  local -r OUTPUT=$(run_fan_setup load-profile "$BAD")

  assert_contains "$OUTPUT" "nothing was changed"
  assert_contains "$OUTPUT" "IDRAC_PASSWORD is not a setting a profile may carry"
  assert_contains "$OUTPUT" "start (60°C) must be below critical (50°C)"
  assert_contains "$OUTPUT" "[zones] rear : slot 9 is not in [slots]"
  assert_contains "$OUTPUT" "[zones] rear : no line for it in [zone fans]"
  assert_contains "$OUTPUT" "\"80:03.0\" is not a PCIe port"
  assert_equals "$BEFORE" "$(cat "$GROUPS_CONF" "$SERVER_CONF")"
}

# --- STATUS_PAGE -----------------------------------------------------------------------------------

function test_the_status_page_shows_the_check_and_every_device() {
  given_the_controller_runs_on_the_r730xd
  given_the_cpu_scale
  given_the_flex_bay_enabled
  export STATUS_PAGE="$TEST_TEMPORARY_DIRECTORY/status/fan.html"
  rm -rf "${STATUS_PAGE%/*}"
  mkdir -p "${STATUS_PAGE%/*}"

  # Two checks : the page is written just after the first one's line, which run_controller may stop at
  run_controller "$CONTROLLER_TEMPERATURE_LINE_PATTERN" 2 > /dev/null
  local -r PAGE=$(cat "$STATUS_PAGE" 2>/dev/null)

  assert_contains "$PAGE" "<title>Fan controller</title>"
  assert_contains "$PAGE" "User interpolated fan profile (62%)"
  assert_contains "$PAGE" "<td>flex1</td><td>HDD</td><td>45</td><td>35</td><td>55</td><td>raising fans</td>"
  assert_contains "$PAGE" "<td>cache</td><td>NVMe</td>" "a device that is only watched is listed too"
  assert_contains "$PAGE" "flex1 45°C" "what drives the fans"
  assert_equals "false" "$([ -e "$STATUS_PAGE.tmp" ] && echo true || echo false)" "the page is written whole, then moved into place"
}

function test_there_is_no_status_page_with_the_kill_switch_off() {
  simulate_server "PowerEdge R730xd" --cpus 2 --cpu-temperatures "33 33"
  export STATUS_PAGE="$TEST_TEMPORARY_DIRECTORY/status/fan.html"
  rm -rf "${STATUS_PAGE%/*}"
  mkdir -p "${STATUS_PAGE%/*}"

  local -r OUTPUT=$(run_controller)

  assert_contains "$OUTPUT" "Extra devices: Disabled"
  [ -e "$STATUS_PAGE" ] && fail "nothing is written with EXTRA_DEVICES off"
  return 0
}

function test_html_in_a_device_name_is_shown_as_text() {
  html_escape ESCAPED '<b>"disk" & co</b>'
  assert_equals '&lt;b&gt;&quot;disk&quot; &amp; co&lt;/b&gt;' "$ESCAPED"
}

# --- fan test ---------------------------------------------------------------------------------------

function given_a_test() {
  printf 'enabled = yes\nends = %s\n' "$1" > "$FAN_TEST_STATE"
  shift
  local LINE
  for LINE in "$@"; do echo "$LINE" >> "$FAN_TEST_STATE"; done
}

function test_a_test_nudges_and_holds_single_fans_on_top_of_the_curve() {
  given_the_controller_runs_on_the_r730xd
  given_six_fans
  export EXTRA_DEVICES=true
  given_the_r730xd
  rescan_extra_devices > /dev/null
  given_a_test "$(( $(date +%s) + 600 ))" "fan 4 = +20" "fan 6 = 35"

  # The first check's comment is the controller's own : the test is named from the second on
  local -r OUTPUT=$(run_controller "$CONTROLLER_TEMPERATURE_LINE_PATTERN" 2)

  # The CPUs at 33°C keep every fan at FAN_SPEED (50%)
  assert_contains "$OUTPUT" "50/50/50/70/50/35"
  assert_contains "$OUTPUT" "Test on, 10 min left: fan 4 +20, fan 6 35%."
  assert_not_equals "0" "$(count_ipmitool_calls_matching "raw 0x30 0x30 0x02 0x03 0x46")" "fan 4 at 70%"
  assert_not_equals "0" "$(count_ipmitool_calls_matching "raw 0x30 0x30 0x02 0x05 0x23")" "fan 6 held at 35%"
  assert_equals "0" "$(count_ipmitool_calls_matching "raw 0x30 0x30 0x02 0x00 ")" "a fan the test leaves alone follows the curve"
}

function test_a_test_rides_on_the_bias() {
  given_the_controller_runs_on_the_r730xd
  given_six_fans
  export EXTRA_DEVICES=true FAN_SPEED_BIAS=20
  given_the_r730xd
  rescan_extra_devices > /dev/null
  given_a_test "$(( $(date +%s) + 600 ))" "fan 1 = -10" "fan 5 = +5"

  local -r OUTPUT=$(run_controller)

  assert_contains "$OUTPUT" "60/65/60/50/55/50" "the bias gives 70/65/60/50/50/50, the test moves fans 1 and 5"
}

function test_a_test_past_its_end_switches_itself_off() {
  export EXTRA_DEVICES=true
  given_the_r730xd
  rescan_extra_devices > /dev/null
  EXTRA_DEVICES_NUMBER_OF_FANS=6
  given_a_test "$(( FAKE_NOW - 1 ))" "fan 4 = +20"
  load_fan_config
  FAN_TEST_ACTIVE=true

  read_fan_test
  compute_per_fan_speeds 50
  compute_extra_devices_comment

  assert_equals "false" "$FAN_TEST_ACTIVE"
  assert_equals "50 50 50 50 50 50" "$EXTRA_DEVICES_FAN_SPEEDS"
  assert_contains "$EXTRA_DEVICES_COMMENT" "Test over, back to normal."
  load_fan_config
  assert_equals "no" "$FAN_TEST_ENABLED" "written off, so a restart does not bring it back"
}

function test_a_test_switched_on_by_hand_gets_the_default_length() {
  export EXTRA_DEVICES=true
  given_the_r730xd
  rescan_extra_devices > /dev/null
  EXTRA_DEVICES_NUMBER_OF_FANS=6
  given_a_test "" "fan 2 = 80" "fan 9 = 50" "fan 3 = fast"
  load_fan_config

  read_fan_test

  assert_equals "true" "$FAN_TEST_ACTIVE"
  assert_equals "30" "$FAN_TEST_MINUTES_LEFT"
  assert_equals "$(( FAKE_NOW + 1800 ))" "$FAN_TEST_ENDS"
  assert_contains "$FAN_TEST_TEXT" "fan 2 80%"
  assert_contains "$FAN_TEST_TEXT" "ignored:"
  assert_equals "|80||||" "$(IFS="|"; echo "${FAN_TEST_CHANGES[*]}")" "only fan 2 is changed, fan 9 is past the 6 fans"
}

function test_fan_test_writes_the_test_and_off_ends_it() {
  export EXTRA_DEVICES=true
  given_the_r730xd
  rescan_extra_devices > /dev/null

  local -r OUTPUT=$(run_fan_setup --test on fan 3-4 +20 fan 6 70 for 15)
  load_fan_config

  assert_contains "$OUTPUT" "Test on, 15 min left"
  assert_contains "$OUTPUT" "fan 3 +20, fan 4 +20, fan 6 70%"
  assert_equals "yes" "$FAN_TEST_ENABLED"
  assert_equals "+20 +20 70" "${FAN_TEST_FANS[3]} ${FAN_TEST_FANS[4]} ${FAN_TEST_FANS[6]}"
  assert_contains "$(cat "$FAN_TEST_STATE")" "fan 6 = 70"
  assert_contains "$(cat "$DEVICES_LIST")" "serial:TESTSAS1" "the devices are kept"

  assert_contains "$(run_fan_setup test off)" "Test off"
  load_fan_config
  assert_equals "no" "$FAN_TEST_ENABLED"
  assert_contains "$(run_fan_setup --test)" "No test running"
}

function test_a_bad_fan_test_changes_nothing() {
  export EXTRA_DEVICES=true
  given_the_r730xd
  rescan_extra_devices > /dev/null

  local -r OUTPUT=$(run_fan_setup --test on fan 4 fast for 999)

  assert_contains "$OUTPUT" "Nothing was changed"
  assert_contains "$OUTPUT" "\"fast\" is not a fan value"
  assert_contains "$OUTPUT" "\"999\" is not a test length"
  assert_command_fails "no test.state is written" test -e "$FAN_TEST_STATE"
}

function test_the_status_page_shows_a_running_test() {
  given_the_controller_runs_on_the_r730xd
  given_six_fans
  export EXTRA_DEVICES=true
  given_the_r730xd
  rescan_extra_devices > /dev/null
  given_a_test "$(( $(date +%s) + 600 ))" "fan 4 = +20"
  export STATUS_PAGE="$TEST_TEMPORARY_DIRECTORY/status/fan.html"
  rm -rf "${STATUS_PAGE%/*}"
  mkdir -p "${STATUS_PAGE%/*}"

  # Two checks : the page is written just after the first one's line, which run_controller may stop at
  run_controller "$CONTROLLER_TEMPERATURE_LINE_PATTERN" 2 > /dev/null

  assert_contains "$(cat "$STATUS_PAGE" 2>/dev/null)" "<div id=\"test\">Test on, 10 min left: fan 4 +20."
}

# --- fan map (fan-test map) -------------------------------------------------------------------------

function test_a_fan_map_raises_single_fans_then_neighbours_up_to_four() {
  source "$REPO_ROOT/fan-setup.sh" --source-only 2>/dev/null || true
  local -r STEPS=$(map_steps 6 | tr '\n' ';')
  assert_equals "1;2;3;4;5;6;1 2;2 3;3 4;4 5;5 6;1 2 3;2 3 4;3 4 5;4 5 6;1 2 3 4;2 3 4 5;3 4 5 6;" "$STEPS"
  assert_equals "1;2;" "$(map_steps 2 | tr '\n' ';')" "never every fan at once"
}

function test_a_fan_map_suggests_the_fewest_fans_that_do_most_of_the_work() {
  source "$REPO_ROOT/fan-setup.sh" --source-only 2>/dev/null || true
  MAP_COLUMNS=(inlet exhaust flex1 cache) MAP_STOPPED=""

  local -r REPORT=$(map_report 6 30 30 8 "1|0 -5 -30 -2" "2|0 -2 -10 -1" "1 2|0 -8 -35 -3")

  assert_contains "$REPORT" "flex1              fans 1        (-3.0 °C ; the best was -3.5 °C with fans 1-2)"
  assert_contains "$REPORT" "exhaust            no set of fans moved it 1 °C or more"
  assert_contains "$REPORT" "cache              no set of fans moved it 1 °C or more"
  assert_contains "$REPORT" "flex1                 -3.0    -1.0    -3.5"
}

function test_fan_test_map_plans_and_runs_through_the_test_switch() {
  given_the_controller_runs_on_the_r730xd
  given_six_fans
  export EXTRA_DEVICES=true IDRAC_HOST=local
  given_the_r730xd
  rescan_extra_devices > /dev/null

  # Every device far below half way to its critical, so the map runs to the end
  sed -i '/^[a-z]/s/=.*/= no   50  90/' "$GROUPS_CONF"

  assert_contains "$(run_fan_setup --test map plan)" "18 steps raising fans to 60% for 8 minutes"

  local -r OUTPUT=$(MAP_SAMPLE_SECONDS=60 MAP_SLEEP_SECONDS=0 run_fan_setup --test map step 2 rest 1 settle 2)
  load_fan_config

  assert_contains "$OUTPUT" "Suggested fans for each place"
  assert_contains "$OUTPUT" "The fans are back to normal."
  assert_equals "no" "$FAN_TEST_ENABLED" "the test switch is left off"
  local -r CSV=$(cat "$FAN_CONFIG_DIRECTORY"/fan-map/fan-map-*.csv)
  assert_contains "$CSV" "time,step,fans %,inlet,exhaust,CPU 1,CPU 2,"
  assert_contains "$CSV" ",fans 3-6,30/30/60/60/60/60,"
}

function test_past_half_way_up_the_curve_a_test_no_longer_holds_fans_below_it() {
  given_the_controller_runs_on_the_r730xd
  given_the_cpu_scale
  given_six_fans
  given_the_flex_bay_enabled
  given_a_test "$(( $(date +%s) + 600 ))" "fan 1 = 30" "fan 2 = +20"

  local -r OUTPUT=$(run_controller "$CONTROLLER_TEMPERATURE_LINE_PATTERN" 2)

  # flex1 at 45°C, half way from 35 to 55, counts as 55°C : half way up the 40 -> 70°C curve, 62%
  assert_contains "$OUTPUT" "62/82/62/62/62/62" "fan 1 is not held at 30% below the curve, fan 2 is still raised"
  assert_contains "$OUTPUT" "past half way up the curve so no fan goes below it"
  assert_equals "0" "$(count_ipmitool_calls_matching "raw 0x30 0x30 0x02 0x00 0x1e")" "fan 1 is never sent 30%"
}

function test_a_fan_map_stops_half_way_to_critical() {
  given_the_controller_runs_on_the_r730xd
  given_six_fans
  export EXTRA_DEVICES=true IDRAC_HOST=local
  given_the_flex_bay_enabled

  # flex1 at 45°C is half way from 35 to 55
  local -r OUTPUT=$(MAP_SAMPLE_SECONDS=60 MAP_SLEEP_SECONDS=0 run_fan_setup --test map step 2 rest 1 settle 2)
  load_fan_config

  assert_contains "$OUTPUT" "Stopped early : flex1 at 45°C, half way from its start to its critical"
  assert_equals "no" "$FAN_TEST_ENABLED" "the test switch is left off"
}

# --- fan zones ------------------------------------------------------------------------------------

# Usage : given_zones "name|places|fans" ... : the places added to server.conf's [zones], the fans to
# fans.conf's, then loaded. given_zones "rear-left|bays 12 13, cache|fans 1 2 : bias 10"
function given_zones() {
  mkdir -p "$FAN_CONFIG_DIRECTORY"
  [ -e "$SERVER_CONF" ] || echo "[zones]" > "$SERVER_CONF"
  [ -e "$FANS_CONF" ] || echo "[zones]" > "$FANS_CONF"
  [ -e "$DEVICES_LIST" ] || : > "$DEVICES_LIST"
  local SPEC NAME PLACES FANS
  for SPEC in "$@"; do
    IFS='|' read -r NAME PLACES FANS <<< "$SPEC"
    [ -n "$PLACES" ] && echo "$NAME = $PLACES" >> "$SERVER_CONF"
    [ -n "$FANS" ] && echo "$NAME = $FANS" >> "$FANS_CONF"
  done
  load_fan_config
}

# The flex bay drives in bays 12 and 13, the hdd group enabled (35 -> 55°C), six fans, the R730xd curve
function given_the_flex_bay_in_its_bays() {
  export EXTRA_DEVICES=true
  given_the_r730xd
  put_in_bay sdl 12
  put_in_bay sdm 13
  given_the_flex_bay_enabled
}

function given_six_fans_on_the_curve() {
  given_the_cpu_scale
  EXTRA_DEVICES_NUMBER_OF_FANS=6 LINE_INTERPOLATION_ENABLED=true PER_FAN_SPEEDS_REFUSED=false
  DECIMAL_FAN_SPEED=50 DECIMAL_HIGH_FAN_SPEED=75
  DETECTED_CPU_TEMPERATURES=(33 33)
}

function test_discovery_reads_the_bay_from_the_sas_controller() {
  given_the_r730xd
  put_in_bay sdm 13
  local -r FOUND=$(discover_extra_devices)
  assert_contains "$FOUND" "serial:TESTSAS1|hdd|flex1|ST600MM0006|unraid|60||45|13"
  assert_contains "$FOUND" "serial:TESTSAS2|hdd|flex2|ST600MM0006|unraid|60||41|" "a drive with no bay reported has none"
  rescan_extra_devices > /dev/null
  assert_contains "$(grep '^flex1 ' "$DEVICES_LIST")" "|  13 |"
}

function test_zones_survive_a_rescan_and_a_test() {
  given_the_flex_bay_in_its_bays
  given_zones "rear-left|bays 12 13, cache|fans 1 2 : bias 10"
  rescan_extra_devices > /dev/null
  load_fan_config
  assert_equals "rear-left|1 2|12 13|cache|10" "${EXTRA_ZONE_NAMES[*]}|${EXTRA_ZONE_FANS[rear-left]}|${EXTRA_ZONE_BAYS[rear-left]}|${EXTRA_ZONE_DEVICES[rear-left]}|${EXTRA_ZONE_BIAS[rear-left]}"
}

function test_a_zone_holds_its_bays_devices_and_cpus() {
  given_the_flex_bay_in_its_bays
  given_six_fans_on_the_curve
  given_zones "rear-left|bays 12 13, cache, i915|fans 1-2" "right|cpu 2|fans 4,5"

  resolve_fan_zones

  assert_equals "true" "$FAN_ZONES_ACTIVE"
  assert_equals "1 2" "${FAN_ZONE_FANS_OF[rear-left]}" "a range of fans"
  assert_equals "rear-left" "${EXTRA_DEVICE_ZONES[serial:TESTSAS1]}" "flex1, by its bay"
  assert_equals "rear-left" "${EXTRA_DEVICE_ZONES[serial:TESTNVME0000000002]}" "cache, by its name"
  assert_equals "rear-left" "${EXTRA_DEVICE_ZONES[pci:0000:84:00.0]}" "a card, by its name without the address"
  assert_equals "" "${EXTRA_DEVICE_ZONES[serial:TESTHDD1]:-}" "parity is in no zone"
  assert_equals "right" "${CPU_ZONES[2]}"
}

function test_what_is_wrong_in_a_zone_is_left_out_and_said() {
  given_the_flex_bay_in_its_bays
  given_six_fans_on_the_curve
  given_zones "a|nothere|fans 2 9" "b|bay 12|fans 7" "c|slot 9|fans 3" "d||fans 3 : bias 45"

  resolve_fan_zones

  assert_equals "2" "${FAN_ZONE_FANS_OF[a]}"
  assert_contains "$FAN_ZONE_PROBLEMS_TEXT" "a has no fan 9"
  assert_contains "$FAN_ZONE_PROBLEMS_TEXT" "a names no device nothere"
  assert_contains "$FAN_ZONE_PROBLEMS_TEXT" "b has no fans this server has, its members drive every fan"
  assert_equals "" "${EXTRA_DEVICE_ZONES[serial:TESTSAS2]:-}" "flex2's zone has no fan, so it drives every fan"
  assert_contains "$FAN_ZONE_PROBLEMS_TEXT" "c names slot 9, which server.conf [slots] does not"
  assert_contains "$FAN_CONFIG_PROBLEMS" "fans.conf d: bias must be 0 to 30" "a bias out of range is left out when the file is read"
}

function test_zones_are_off_without_single_fan_control_or_a_curve() {
  given_the_flex_bay_in_its_bays
  given_six_fans_on_the_curve
  given_zones "rear-left|bays 12 13|fans 1 2"
  PER_FAN_SPEEDS_REFUSED=true
  resolve_fan_zones
  assert_equals "false" "$FAN_ZONES_ACTIVE" "the iDRAC refused a single fan"
  PER_FAN_SPEEDS_REFUSED=false LINE_INTERPOLATION_ENABLED=false
  resolve_fan_zones
  assert_equals "false" "$FAN_ZONES_ACTIVE" "no curve"
  LINE_INTERPOLATION_ENABLED=true EXTRA_DEVICES_NUMBER_OF_FANS=0
  resolve_fan_zones
  assert_equals "false" "$FAN_ZONES_ACTIVE" "no fans"
}

function test_a_hot_zone_raises_its_own_fans_only() {
  given_the_flex_bay_in_its_bays
  given_six_fans_on_the_curve
  given_zones "rear-left|bays 12 13|fans 1 2"

  refresh_extra_devices
  compute_temperature_for_the_fan_curve 33
  compute_per_fan_speeds "$(compute_interpolated_fan_speed "$TEMPERATURE_FOR_THE_FAN_CURVE")"

  # flex1 at 45°C, half way from 35 to 55, counts as 55°C : 62% on the 40 -> 70°C, 50 -> 75% curve
  assert_equals "33" "$TEMPERATURE_FOR_THE_FAN_CURVE" "the flex bay no longer drives every fan"
  assert_equals "62 62 50 50 50 50" "$EXTRA_DEVICES_FAN_SPEEDS"
  assert_equals "flex1 45°C drives rear-left (fans 1 2)" "$FAN_ZONES_DRIVING"
}

function test_a_cpu_in_a_zone_drives_its_fans_and_the_rest_follow_the_others() {
  given_the_flex_bay_in_its_bays
  given_six_fans_on_the_curve
  given_zones "cpu2|cpu 2|fans 4 5"
  DETECTED_CPU_TEMPERATURES=(41 64)

  refresh_extra_devices
  compute_temperature_for_the_fan_curve 64
  compute_per_fan_speeds "$(compute_interpolated_fan_speed "$TEMPERATURE_FOR_THE_FAN_CURVE")"

  # CPU 1 at 41°C runs every fan at 50%, CPU 2 at 64°C asks for 70% on fans 4 and 5 ; flex1, in no zone,
  # still drives every fan at 62%
  assert_equals "55" "$TEMPERATURE_FOR_THE_FAN_CURVE" "flex1, placed at 55°C, is the hottest outside the zones"
  assert_equals "62 62 62 70 70 62" "$EXTRA_DEVICES_FAN_SPEEDS"
  assert_equals "CPU 2 64°C drives cpu2 (fans 4 5)" "$FAN_ZONES_DRIVING"
}

function test_a_zone_bias_replaces_the_side_bias_on_its_fans() {
  given_six_fans_on_the_curve
  given_zones "rear-left||fans 1 2 : bias 10"
  FAN_SPEED_BIAS_ENABLED=true FAN_SPEED_BIAS_POINTS=(20 15 10 0 0 0)
  resolve_fan_zones
  compute_per_fan_speeds 50
  assert_equals "60 60 60 50 50 50" "$EXTRA_DEVICES_FAN_SPEEDS" "fans 1 and 2 get the zone's 10, fan 3 keeps the side bias"
}

function test_no_fan_runs_more_than_30_points_below_the_fastest() {
  given_six_fans_on_the_curve
  given_zones "hot||fans 1 2"
  resolve_fan_zones
  # shellcheck disable=SC2154 # an associative array declared in extra_devices.sh, keyed by zone name
  FAN_ZONE_SPEED[hot]=95
  compute_per_fan_speeds 50
  assert_equals "95 95 65 65 65 65" "$EXTRA_DEVICES_FAN_SPEEDS"
}

function test_a_missing_device_raises_the_zones_too() {
  given_six_fans_on_the_curve
  given_zones "hot||fans 1 2"
  resolve_fan_zones
  FAN_ZONE_SPEED[hot]=62
  EXTRA_DEVICES_MISSING_BOOST=10
  compute_per_fan_speeds 60
  assert_equals "72 72 60 60 60 60" "$EXTRA_DEVICES_FAN_SPEEDS" "every fan gets the boost : the curve's 60 already has it"
}

function test_the_controller_runs_the_flex_bay_zone_on_fans_1_and_2() {
  given_the_controller_runs_on_the_r730xd
  given_six_fans
  given_the_flex_bay_in_its_bays
  given_zones "rear-left|bays 12 13|fans 1 2"

  local -r OUTPUT=$(run_controller "$CONTROLLER_TEMPERATURE_LINE_PATTERN" 2)

  assert_contains "$OUTPUT" "Fan zones: Enabled"
  assert_contains "$OUTPUT" "rear-left: fans 1 2: flex2 (bay 12), flex1 (bay 13)"
  assert_contains "$OUTPUT" "62/62/50/50/50/50"
  assert_contains "$OUTPUT" "flex1 45°C drives rear-left (fans 1 2)."
  assert_contains "$OUTPUT" "User interpolated fan profile (50%)" "the CPUs alone set every fan"
  assert_not_equals "0" "$(count_ipmitool_calls_matching "raw 0x30 0x30 0x02 0x00 0x3e")" "fan 1 at 62%"
  assert_equals "0" "$(count_ipmitool_calls_matching "raw 0x30 0x30 0x02 0x02 ")" "fan 3 is left to the broadcast command"
}

function test_the_status_page_shows_the_zones() {
  given_the_controller_runs_on_the_r730xd
  given_six_fans
  given_the_flex_bay_in_its_bays
  given_zones "rear-left|bays 12 13|fans 1 2"
  export STATUS_PAGE="$TEST_TEMPORARY_DIRECTORY/status/fan.html"
  rm -rf "${STATUS_PAGE%/*}"
  mkdir -p "${STATUS_PAGE%/*}"

  run_controller "$CONTROLLER_TEMPERATURE_LINE_PATTERN" 2 > /dev/null

  assert_contains "$(cat "$STATUS_PAGE")" "<tr><td>rear-left</td><td>1 2</td><td>flex1 45°C</td><td>62%</td></tr>"
}

# --- starting from a profile or from nothing, ai-prompt, check (fan-setup.sh) ----------------------

function given_the_model() {
  mkdir -p "$EXTRA_DEVICES_SYS_ROOT/class/dmi/id"
  echo "$1" > "$EXTRA_DEVICES_SYS_ROOT/class/dmi/id/product_name"
}

function test_the_first_run_offers_the_profile_made_on_this_model() {
  given_the_r730xd
  given_the_model "PowerEdge R730xd"
  given_six_fans

  local -r OUTPUT=$(printf 'y\ny\ny\ny\ny\n' | run_fan_setup)
  load_fan_config

  assert_contains "$OUTPUT" "Profile dell/r730xd/12lff-flexbay fits this PowerEdge R730xd"
  assert_contains "$OUTPUT" "Loaded dell/r730xd/12lff-flexbay"
  assert_equals "7" "${#EXTRA_ZONE_NAMES[@]}" "the profile's zones are in server.conf and fans.conf"
  assert_equals "50 70" "${EXTRA_GROUP_START[nvme]} ${EXTRA_GROUP_CRITICAL[nvme]}" "the group questions came after, with the profile's limits"
  assert_contains "$OUTPUT" "start 50°C, critical 70°C"
}

function test_the_first_run_says_how_to_build_a_profile_when_none_fits() {
  given_the_r730xd
  given_the_model "PowerEdge R640"
  given_six_fans

  local -r OUTPUT=$(printf 'y\ny\ny\ny\ny\n' | run_fan_setup)

  assert_contains "$OUTPUT" "No profile matches this server (PowerEdge R640, 6 fans)."
  assert_contains "$OUTPUT" "fan-setup ai-prompt"
  assert_contains "$OUTPUT" "fan-test map"
  assert_not_contains "$OUTPUT" "Load its group limits"
}

function test_a_profile_for_another_fan_count_is_not_offered() {
  source "$REPO_ROOT/fan-setup.sh" --source-only 2>/dev/null || true
  PROFILES_SHIPPED="$REPO_ROOT/profiles"

  assert_equals "dell/r730xd/12lff-flexbay" "$(matching_profiles "PowerEdge R730xd" 6)"
  assert_equals "" "$(matching_profiles "PowerEdge R730xd" 4)"
  assert_equals "dell/r730xd/12lff-flexbay" "$(matching_profiles "PowerEdge R730xd" 0)" "an iDRAC that did not answer rules nothing out"
}

function test_the_ai_prompt_carries_the_server_facts_but_no_serial_numbers() {
  given_the_r730xd
  given_the_model "PowerEdge R730xd"
  given_six_fans
  rescan_extra_devices > /dev/null

  local -r OUTPUT=$(run_fan_setup --ai-prompt)

  assert_contains "$OUTPUT" "My server:"
  assert_contains "$OUTPUT" "Model: PowerEdge R730xd"
  assert_contains "$OUTPUT" "Fan6 RPM"
  assert_contains "$OUTPUT" "flex1"
  assert_contains "$OUTPUT" "No fan map yet."
  assert_not_contains "$OUTPUT" "TESTSAS1"
  assert_not_contains "$OUTPUT" "TESTNVME0000000001"
}

function test_the_check_says_what_is_right_and_what_to_fix() {
  given_the_r730xd
  given_the_model "PowerEdge R730xd"
  given_six_fans
  rescan_extra_devices > /dev/null
  run_fan_setup load-profile dell/r730xd/12lff-flexbay > /dev/null

  local OUTPUT
  OUTPUT=$(EXTRA_DEVICES=true HIGH_FAN_SPEED=75 FAN_SPEED=30 run_fan_setup --check)

  assert_contains "$OUTPUT" "OK   iDRAC answers and reports 6 fans"
  assert_contains "$OUTPUT" "OK   fan zones:"
  assert_contains "$OUTPUT" "rear-left: fans 1 2, bias +10"
  assert_contains "$OUTPUT" "OK   profile: dell/r730xd/12lff-flexbay"
  assert_contains "$OUTPUT" "profiles for this model: dell/r730xd/12lff-flexbay"
  assert_contains "$OUTPUT" "No problems found"

  OUTPUT=$(EXTRA_DEVICES=false run_fan_setup --check)
  assert_contains "$OUTPUT" "!!   EXTRA_DEVICES is not true"
  assert_contains "$OUTPUT" "!!   HIGH_FAN_SPEED is not set"
  assert_contains "$OUTPUT" "!!   fan zones:"
  assert_contains "$OUTPUT" "3 to fix"
}

function test_checking_the_fans_raises_fan_1_and_always_ends_the_test() {
  given_the_r730xd
  rescan_extra_devices > /dev/null
  source "$REPO_ROOT/fan-setup.sh" --source-only 2>/dev/null || true
  CHECK_FANS_WAIT_SECONDS=0
  # read_fan_rpms runs in a $(...) : the first reading leaves a mark on disk for the second
  local -r READ_ONCE="$TEST_TEMPORARY_DIRECTORY/read-once"
  # shellcheck disable=SC2329 # check_fans calls it
  function read_fan_rpms() {
    if [ -e "$READ_ONCE" ]; then echo "9600 6500 6400"; else touch "$READ_ONCE"; echo "6400 6400 6400"; fi
  }

  local OUTPUT
  OUTPUT=$(check_fans)
  load_fan_config
  assert_contains "$OUTPUT" "OK : fan 1 rose on its own"
  assert_contains "$OUTPUT" "fan 1: 6400 -> 9600 RPM"
  assert_equals "no" "$FAN_TEST_ENABLED" "the test is off afterwards"

  # shellcheck disable=SC2329 # check_fans calls it
  function read_fan_rpms() { echo "6400 6400 6400"; }
  OUTPUT=$(check_fans)
  load_fan_config
  assert_contains "$OUTPUT" "Fan 1 did not rise on its own"
  assert_equals "no" "$FAN_TEST_ENABLED"
}

# --- places : slots, and the log only speaking when something changes -------------------------------

function test_a_card_is_in_a_zone_by_the_slot_its_port_is_in() {
  given_the_flex_bay_in_its_bays
  given_six_fans_on_the_curve
  given_zones "right-middle|slot 4, cpu 2|fans 4 5"
  printf '[slots]\nslot 4 = 0000:84:00.0\n' >> "$SERVER_CONF"
  load_fan_config

  resolve_fan_zones

  assert_equals "right-middle" "${EXTRA_DEVICE_ZONES[pci:0000:84:00.0]}" "the GPU, by the slot its port is in"
  assert_equals "slot 4" "$(device_place pci:0000:84:00.0)"
  assert_equals "bay 13" "$(device_place serial:TESTSAS1)"
  assert_equals "port 0000:82:01.0" "$(device_place serial:TESTNVME0000000002)" "a card in no named slot is shown by its port"
}

function test_the_log_names_what_drives_the_zones_only_when_it_changes() {
  export EXTRA_DEVICES=true
  FAN_TEST_ACTIVE=false FAN_TEST_JUST_ENDED=false
  FAN_ZONES_DRIVING="flex1 45°C drives rear-left (fans 1 2)" FAN_ZONES_DRIVING_KEY="flex1 drives rear-left"
  compute_extra_devices_comment
  assert_equals "flex1 45°C drives rear-left (fans 1 2)." "$EXTRA_DEVICES_COMMENT"

  FAN_ZONES_DRIVING="flex1 46°C drives rear-left (fans 1 2)"
  compute_extra_devices_comment
  assert_empty "$EXTRA_DEVICES_COMMENT" "a degree warmer is not news"

  FAN_ZONES_DRIVING="" FAN_ZONES_DRIVING_KEY=""
  compute_extra_devices_comment
  assert_equals "No zone is above the curve, every fan follows it." "$EXTRA_DEVICES_COMMENT"
}

# --- fan-setup commands : show, move, group, zone, slot, forget --------------------------------------

function given_the_files_from_the_r730xd() {
  given_the_r730xd
  put_in_bay sdl 12
  put_in_bay sdm 13
  rescan_extra_devices > /dev/null
}

function test_groups_are_made_and_devices_moved_into_them() {
  given_the_files_from_the_r730xd

  assert_contains "$(run_fan_setup move flex1 to flexbay)" "There is no group \"flexbay\""
  assert_contains "$(run_fan_setup group flexbay yes 60 50)" "Nothing was changed : start (60°C) must be below critical (50°C)"
  assert_contains "$(run_fan_setup group flexbay yes 38 50 model ST600*)" "flexbay = yes 38 50 : model ST600*"
  assert_contains "$(run_fan_setup move bays 12-13 parity to flexbay)" "Moved flex2, flex1, parity to flexbay (start 38°C, critical 50°C, use yes)"
  assert_contains "$(run_fan_setup move nothere to flexbay)" "Nothing was moved : no device nothere"
  load_fan_config
  assert_equals "yes|38|50" "$(extra_device_settings serial:TESTSAS1)"
  assert_equals "flexbay" "${EXTRA_DEVICE_GROUP[serial:TESTHDD1]}"

  assert_contains "$(run_fan_setup group flexbay no)" "flexbay = no 38 50 : model ST600*" "use changed, limits kept"
  assert_contains "$(run_fan_setup group hdd delete)" "hdd is a type's own group"
  assert_contains "$(run_fan_setup group flexbay delete)" "Deleted group flexbay"
  load_fan_config
  assert_equals "hdd" "${EXTRA_DEVICE_GROUP[serial:TESTSAS1]}" "back in its type's group"
  assert_not_contains "$(cat "$GROUPS_CONF")" "flexbay"
}

function test_slots_and_zones_are_set_by_name_and_place() {
  given_the_files_from_the_r730xd
  given_six_fans

  assert_contains "$(run_fan_setup zone rear-left add slot 6)" "there is no slot 6 yet : name it with fan-setup slot 6 <port>"
  assert_contains "$(run_fan_setup slot 6 cache cache2)" "slot 6 = 0000:82:01.0 0000:82:00.0" "a slot by the cards in it"
  assert_contains "$(run_fan_setup slot 4 nothere)" "\"nothere\" is not a port"
  assert_contains "$(run_fan_setup zone rear-left add bays 12 13 slot 6)" "rear-left = bays 12 13, slot 6"
  assert_contains "$(run_fan_setup zone rear-left fans 1 2)" "rear-left = bays 12 13, slot 6 : fans 1 2"
  assert_contains "$(run_fan_setup zone rear-left bias 45)" "bias must be 0 to 30"
  assert_contains "$(run_fan_setup zone rear-left bias 10)" "fans 1 2, bias 10"
  assert_contains "$(run_fan_setup zone rear-left add bay 13 flex1)" "rear-left = bays 12 13, slot 6, flex1" "each place once"
  assert_contains "$(run_fan_setup zone rear-left remove bay 13 flex1)" "rear-left = bay 12, slot 6"
  assert_contains "$(cat "$SERVER_CONF")" "rear-left = bay 12, slot 6"
  assert_contains "$(cat "$FANS_CONF")" "rear-left = fans 1 2 : bias 10"

  local -r ZONES=$(run_fan_setup show zones)
  assert_contains "$ZONES" "rear-left  fans 1 2    bias 10  bay 12, slot 6"
  assert_contains "$ZONES" "-> flex2, cache, cache2"
  assert_contains "$(run_fan_setup show slots)" "slot 6   0000:82:01.0 0000:82:00.0"
  assert_contains "$(run_fan_setup show slots)" "no slot  0000:84:00.0                 i915 (0000:84:00.0)"
  assert_contains "$(run_fan_setup show fans)" "fan 2   rear-left +10"
  local -r DEVICES=$(run_fan_setup show devices)
  assert_contains "$DEVICES" "flex2               hdd   hdd        bay 12" "the name column fits the longest name"
  assert_contains "$DEVICES" "i915 (0000:84:00.0) gpu   gpu" "the longest name keeps its row in line"

  assert_contains "$(run_fan_setup zone rear-left delete)" "Deleted zone rear-left"
  assert_contains "$(run_fan_setup slot 6 delete)" "Deleted slot 6"
  load_fan_config
  assert_equals "0|0" "${#EXTRA_ZONE_NAMES[@]}|${#SERVER_SLOT_NAMES[@]}"
}

function test_only_a_missing_device_can_be_forgotten() {
  given_the_files_from_the_r730xd
  given_unraid_disks "parity|ST12000NM001G-2MV103_TESTHDD1|22" "flex1|ST600MM0006_TESTSAS1_x|45"
  rescan_extra_devices > /dev/null

  assert_contains "$(run_fan_setup forget flex1)" "flex1 is still here"
  assert_contains "$(run_fan_setup forget flex2)" "Forgot flex2"
  load_fan_config
  assert_equals "" "${EXTRA_DEVICE_NAME[serial:TESTSAS2]:-}"
}

function test_show_lists_every_part_of_the_setup() {
  given_the_files_from_the_r730xd
  given_the_model "PowerEdge R730xd"
  run_fan_setup load-profile dell/r730xd/12lff-flexbay > /dev/null

  local -r OUTPUT=$(run_fan_setup show)

  assert_contains "$OUTPUT" "Server: PowerEdge R730xd, profile dell/r730xd/12lff-flexbay"
  assert_contains "$OUTPUT" "Groups (groups.conf)"
  assert_contains "$OUTPUT" "Devices (devices.list)"
  assert_contains "$OUTPUT" "Zones (places in server.conf, fans in fans.conf)"
  assert_contains "$OUTPUT" "fan 1   rear-left +10, front-left"
  assert_contains "$OUTPUT" "left wall, in front of the rear flex bay"
  assert_contains "$OUTPUT" "Slots (server.conf)"
  assert_contains "$(run_fan_setup show nonsense)" "Usage: fan-setup show"
}
