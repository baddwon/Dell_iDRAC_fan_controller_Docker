#!/bin/bash

# SPDX-FileCopyrightText: 2020-2026 Tigerblue77 and the Dell iDRAC fan controller Docker image contributors
# SPDX-License-Identifier: AGPL-3.0-only

# Extra devices (extra_devices.sh, fan-setup.sh) : discovery from /sys and Unraid, devices.conf and its
# rescans, devices placed on the CPU fan curve, the hysteresis, the missing-device escalation, and the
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
  make_nvme 0 PHLJ2530000V2P0BGN 41850
  make_nvme 1 PHLJ253000192P0BGN 45850
  make_pci_card 2 0000:84:00.0 0x030000 i915 49000
  make_pci_card 3 0000:00:1f.2 0x010601 ahci 30000
  make_block sdh ZTN04YY4
  make_block sdl S0M045B5
  make_block sdm S0M42EC0
  given_unraid_disks \
    "parity|ST12000NM001G-2MV103_ZTN04YY4|22" \
    "disk1|ST12000NM001G-2MV103_ZTN0W2JN|*" \
    "disk7||*" \
    "cache|INTEL_SSDPE2KX020T8_PHLJ253000192P0BGN|46" \
    "cache2|INTEL_SSDPE2KX020T8_PHLJ2530000V2P0BGN|42" \
    "frigate|ST600MM0006_S0M42EC0_35000c5007ed96637|45" \
    "frigate2|ST600MM0006_S0M045B5_35000c5005f936cdf|41" \
    "flash|SanDisk_Cruzer_Fit_4C53-0:0|*"
  printf 'Current Drive Temperature:     45 C\nDrive Trip Temperature:        60 C\n' > "$UNRAID_EMHTTP/smart/frigate"
  printf 'Current Drive Temperature:     41 C\nDrive Trip Temperature:        60 C\n' > "$UNRAID_EMHTTP/smart/frigate2"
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
  sed -i '/^\[group hdd\]/,/^critical/ { s/^enabled .*/enabled   = yes/; s/^start .*/start     = 35/; s/^critical .*/critical  = 55/ }' "$DEVICES_CONF"
  load_devices_conf
}

FAKE_NOW=1000000
function extra_devices_now() { echo "$FAKE_NOW"; }

# --- discovery ------------------------------------------------------------------------------------

function test_discovery_finds_every_device_once_and_by_serial() {
  given_the_r730xd
  local -r FOUND=$(discover_extra_devices)

  assert_contains "$FOUND" "serial:PHLJ253000192P0BGN|nvme|cache|INTEL SSDPE2KX020T8|hwmon|79||45" "an NVMe pool : hwmon reading, Unraid name"
  assert_contains "$FOUND" "pci:0000:84:00.0|gpu|i915 (0000:84:00.0)|i915|hwmon|||49"
  assert_contains "$FOUND" "serial:S0M42EC0|hdd|frigate|ST600MM0006|unraid|60||45" "a SAS drive and its trip temperature"
  assert_contains "$FOUND" "serial:ZTN0W2JN|hdd|disk1|ST12000NM001G-2MV103|" "a drive sysfs does not name is still found, its serial read out of Unraid's id"
  assert_contains "$FOUND" "|spun down"
  assert_not_contains "$FOUND" "flash"
  assert_not_contains "$FOUND" "disk7" "an empty slot is not a device"
  assert_not_contains "$FOUND" "ahci" "a storage controller is not a card to cool for"
  assert_equals "1" "$(grep -c PHLJ253000192P0BGN <<< "$FOUND")" "the NVMe pool is listed once, not twice"
}

function test_discovery_without_unraid_still_finds_the_cards() {
  make_nvme 0 PHLJ2530000V2P0BGN 41850
  local -r FOUND=$(discover_extra_devices)
  assert_contains "$FOUND" "serial:PHLJ2530000V2P0BGN|nvme|nvme0|"
  assert_not_contains "$FOUND" "|hdd|"
}

# --- devices.conf ---------------------------------------------------------------------------------

function test_the_first_scan_writes_every_group_disabled_with_the_worst_limit() {
  given_the_r730xd
  rescan_extra_devices > /dev/null
  load_devices_conf

  assert_equals "no no no no" "${EXTRA_GROUP_ENABLED[hdd]} ${EXTRA_GROUP_ENABLED[nvme]} ${EXTRA_GROUP_ENABLED[gpu]} ${EXTRA_GROUP_ENABLED[other]}"
  assert_equals "55 35" "${EXTRA_GROUP_CRITICAL[hdd]} ${EXTRA_GROUP_START[hdd]}" \
    "the SATA drives publish nothing, so the 55°C default is lower than the SAS drives' 60°C"
  assert_equals "79 54" "${EXTRA_GROUP_CRITICAL[nvme]} ${EXTRA_GROUP_START[nvme]}" "every NVMe drive publishes 79°C, so 79°C it is"
  assert_contains "$(cat "$DEVICES_CONF")" "[device serial:S0M42EC0]"
  assert_contains "$(cat "$DEVICES_CONF")" "#  Hard drives (SATA and SAS)"
}

function test_a_rescan_keeps_what_the_user_set_adds_new_devices_and_marks_missing_ones() {
  given_the_r730xd
  rescan_extra_devices > /dev/null
  sed -i 's/^enabled   = no/enabled   = yes/' "$DEVICES_CONF"
  sed -i '/^\[device serial:S0M42EC0\]/,/^status/ s/^critical .*/critical            = 50/' "$DEVICES_CONF"

  given_unraid_disks "parity|ST12000NM001G-2MV103_ZTN04YY4|22" "disk1|ST12000NM001G-2MV103_ZTN0W2JN|*" "frigate|ST600MM0006_S0M42EC0_x|45" "newdisk|WDC_WD40EFRX-68N_WD-NEW123|30"
  local -r CHANGES=$(rescan_extra_devices)
  load_devices_conf

  assert_contains "$CHANGES" "added   serial:WD-NEW123"
  assert_contains "$CHANGES" "missing serial:S0M045B5"
  assert_equals "yes" "${EXTRA_GROUP_ENABLED[hdd]}" "a group the user enabled stays enabled"
  assert_equals "50" "${EXTRA_DEVICE_CRITICAL[serial:S0M42EC0]}" "a limit the user set is kept"
  assert_equals "missing" "${EXTRA_DEVICE_STATUS[serial:S0M045B5]}" "a removed drive is kept, marked missing"
  assert_equals "group" "${EXTRA_DEVICE_ENABLED[serial:WD-NEW123]}"
}

function test_devices_conf_reads_comments_spaces_and_blank_values() {
  mkdir -p "$(dirname "$DEVICES_CONF")"
  printf '# comment\n\n[group hdd]\nenabled = yes   # trailing\n  start=30\ncritical =  50\n[device serial:ABC]\nname = my drive\ngroup = hdd\ncritical =\n' > "$DEVICES_CONF"
  load_devices_conf

  assert_equals "yes 30 50" "${EXTRA_GROUP_ENABLED[hdd]} ${EXTRA_GROUP_START[hdd]} ${EXTRA_GROUP_CRITICAL[hdd]}"
  assert_equals "my drive" "${EXTRA_DEVICE_NAME[serial:ABC]}"
  assert_equals "yes|30|50" "$(extra_device_settings serial:ABC)" "a blank device value follows its group"
}

# --- the curve ------------------------------------------------------------------------------------

function test_a_hot_device_is_placed_on_the_cpu_scale_and_drives_the_curve() {
  given_the_cpu_scale
  given_the_flex_bay_enabled
  refresh_extra_devices

  # frigate at 45°C on a 35 -> 55°C range is half way, so half way along 40 -> 70°C : 55°C
  compute_temperature_for_the_fan_curve 33
  assert_equals "55" "$TEMPERATURE_FOR_THE_FAN_CURVE"
  assert_equals "frigate 45°C" "$EXTRA_DEVICES_DRIVING"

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
  assert_contains "$EXTRA_DEVICES_TABLE_CELLS" "frigate  45°C" "frigate is the hottest drive"
  assert_contains "$EXTRA_DEVICES_TABLE_CELLS" "cache  45°C" "the NVMe group is shown though it is not enabled"
  assert_contains "$EXTRA_DEVICES_TABLE_CELLS" "i915  49°C" "a GPU is named without its PCI address"
  # Each cell is as wide as its heading, so the columns stay aligned (°C counted as two columns)
  local -r CELLS_WITHOUT_DEGREES="${EXTRA_DEVICES_TABLE_CELLS//°/x}"
  assert_equals "${#EXTRA_DEVICES_TABLE_HEADING}" "${#CELLS_WITHOUT_DEGREES}"
}

function test_a_group_that_is_all_spun_down_says_so() {
  export EXTRA_DEVICES=true
  given_unraid_disks "disk1|ST12000NM001G-2MV103_ZTN0W2JN|*" "disk2|ST12000NM001G-2MV103_ZLW2KJAV|*"
  rescan_extra_devices > /dev/null
  build_extra_devices_table_heading
  refresh_extra_devices
  assert_contains "$EXTRA_DEVICES_TABLE_CELLS" "spun down"
}

function test_a_device_at_its_critical_temperature_is_overheating() {
  given_the_cpu_scale
  given_the_flex_bay_enabled
  given_unraid_disks "parity|ST12000NM001G-2MV103_ZTN04YY4|22" "frigate|ST600MM0006_S0M42EC0_x|56" "frigate2|ST600MM0006_S0M045B5_x|41"
  refresh_extra_devices
  OVERHEATING_CPUS_AND_TEMPERATURES=()

  assert_command_succeeds "56°C is over 55°C" is_any_extra_device_overheating
  assert_contains "${OVERHEATING_CPUS_AND_TEMPERATURES[*]}" "frigate 56"
}

function test_a_fall_waits_then_steps_down_and_a_rise_is_immediate() {
  given_the_cpu_scale
  given_the_flex_bay_enabled
  refresh_extra_devices
  compute_temperature_for_the_fan_curve 33
  assert_equals "55" "$TEMPERATURE_FOR_THE_FAN_CURVE"

  given_unraid_disks "parity|ST12000NM001G-2MV103_ZTN04YY4|22" "frigate|ST600MM0006_S0M42EC0_x|37" "frigate2|ST600MM0006_S0M045B5_x|37"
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

  given_unraid_disks "parity|ST12000NM001G-2MV103_ZTN04YY4|22" "frigate|ST600MM0006_S0M42EC0_x|45" "frigate2|ST600MM0006_S0M045B5_x|41"
  refresh_extra_devices
  compute_temperature_for_the_fan_curve 33
  assert_equals "55" "$TEMPERATURE_FOR_THE_FAN_CURVE" "a rise is followed at once"
}

function test_a_missing_device_raises_the_fans_ten_percent_per_check_up_to_100() {
  given_the_cpu_scale
  given_the_flex_bay_enabled
  given_unraid_disks "parity|ST12000NM001G-2MV103_ZTN04YY4|22" "frigate|ST600MM0006_S0M42EC0_x|40"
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
  assert_contains "${EXTRA_DEVICES_MISSING[*]}" "frigate"
}

function test_spun_down_drives_are_cool_not_missing() {
  given_the_cpu_scale
  given_the_flex_bay_enabled
  given_unraid_disks "parity|ST12000NM001G-2MV103_ZTN04YY4|*" "disk1|ST12000NM001G-2MV103_ZTN0W2JN|*" "frigate|ST600MM0006_S0M42EC0_x|*" "frigate2|ST600MM0006_S0M045B5_x|*"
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
  assert_contains "$OUTPUT" "frigate (serial:S0M42EC0): start 35°C, critical 55°C"
  assert_contains "$OUTPUT" "User interpolated fan profile (62%)"
  assert_not_equals "0" "$(count_ipmitool_calls_matching "$FAN_SPEED_COMMAND 0x3e")" "62% is 0x3e"
}

function test_the_controller_hands_the_fans_to_dell_for_a_critical_device() {
  given_the_controller_runs_on_the_r730xd
  given_the_cpu_scale
  given_the_flex_bay_enabled
  given_unraid_disks "parity|ST12000NM001G-2MV103_ZTN04YY4|22" "frigate|ST600MM0006_S0M42EC0_x|56" "frigate2|ST600MM0006_S0M045B5_x|41"

  local -r OUTPUT=$(run_controller)

  assert_contains "$OUTPUT" "frigate temperature is too high"
  assert_not_equals "0" "$(count_ipmitool_calls_matching "$DELL_DEFAULT_FAN_CONTROL_COMMAND")"
  assert_equals "0" "$(count_ipmitool_calls_matching "$FAN_SPEED_COMMAND")" "no user speed while a device is critical"
}

function test_the_controller_writes_devices_conf_on_first_start() {
  given_the_controller_runs_on_the_r730xd
  export EXTRA_DEVICES=true
  given_the_r730xd

  local -r OUTPUT=$(run_controller)

  assert_contains "$OUTPUT" "first start, discovering devices"
  assert_contains "$OUTPUT" "none enabled yet"
  assert_contains "$(cat "$DEVICES_CONF")" "[device serial:S0M42EC0]"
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
  [ -e "$DEVICES_CONF" ] && fail "nothing is written with the switch off"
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

function test_the_shipped_profile_loads_and_prints_its_settings() {
  given_the_r730xd
  rescan_extra_devices > /dev/null

  local -r OUTPUT=$(run_fan_setup --load-profile dell-r730xd-12lff-flexbay)
  load_devices_conf

  assert_contains "$OUTPUT" "-e FAN_SPEED_BIAS=0" "the zones replace the side bias"
  assert_contains "$OUTPUT" "-e EXTRA_DEVICES=true"
  assert_contains "$OUTPUT" "7 fan zones (rear-left right-middle cpu1"
  assert_equals "1 2|12 13|cache cache2|10" "${EXTRA_ZONE_FANS[rear-left]}|${EXTRA_ZONE_BAYS[rear-left]}|${EXTRA_ZONE_DEVICES[rear-left]}|${EXTRA_ZONE_BIAS[rear-left]}"
  assert_equals "4 5|i915|2" "${EXTRA_ZONE_FANS[right-middle]}|${EXTRA_ZONE_DEVICES[right-middle]}|${EXTRA_ZONE_CPUS[right-middle]}"
  assert_equals "3 4 5" "${EXTRA_ZONE_BAYS[front-middle-left]}" "the front columns count down"
  assert_contains "$OUTPUT" "fan 1 side: left"
  assert_equals "yes 40 55" "${EXTRA_GROUP_ENABLED[hdd]} ${EXTRA_GROUP_START[hdd]} ${EXTRA_GROUP_CRITICAL[hdd]}"
  assert_equals "yes 50 70" "${EXTRA_GROUP_ENABLED[nvme]} ${EXTRA_GROUP_START[nvme]} ${EXTRA_GROUP_CRITICAL[nvme]}"
  assert_equals "no" "${EXTRA_GROUP_ENABLED[other]}" "a group the profile leaves out is kept as it was"
  assert_contains "$(cat "$DEVICES_CONF")" "[device serial:S0M42EC0]" "single devices are kept"
}

function test_a_saved_profile_holds_the_settings_and_limits_but_no_serials() {
  given_the_r730xd
  rescan_extra_devices > /dev/null
  run_fan_setup --load-profile dell-r730xd-12lff-flexbay > /dev/null

  local OUTPUT
  OUTPUT=$(FAN_SPEED=30 FAN_SPEED_BIAS=15 run_fan_setup --save-profile mine)
  local -r SAVED="$TEST_TEMPORARY_DIRECTORY/config/profiles/mine.conf"

  assert_contains "$OUTPUT" "Saved $SAVED"
  assert_contains "$(cat "$SAVED")" "FAN_SPEED_BIAS"
  assert_contains "$(cat "$SAVED")" "[group hdd]"
  assert_not_contains "$(cat "$SAVED")" "S0M42EC0"
  assert_contains "$(run_fan_setup --profiles)" "mine"
  # What was saved loads back
  assert_contains "$(run_fan_setup --load-profile mine)" "-e FAN_SPEED_BIAS=15"
}

function test_a_bad_profile_changes_nothing() {
  given_the_r730xd
  rescan_extra_devices > /dev/null
  local -r BEFORE=$(cat "$DEVICES_CONF")
  local -r BAD="$TEST_TEMPORARY_DIRECTORY/bad.conf"
  printf '[settings]\nIDRAC_PASSWORD = calvin\n\n[group hdd]\nenabled = yes\nstart = 60\ncritical = 50\n' > "$BAD"

  local -r OUTPUT=$(run_fan_setup --load-profile "$BAD")

  assert_contains "$OUTPUT" "nothing was changed"
  assert_contains "$OUTPUT" "IDRAC_PASSWORD is not a setting a profile may carry"
  assert_contains "$OUTPUT" "start (60°C) must be below critical (50°C)"
  assert_equals "$BEFORE" "$(cat "$DEVICES_CONF")"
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
  assert_contains "$PAGE" "<td>frigate</td><td>HDD</td><td>45</td><td>35</td><td>55</td><td>raising fans</td>"
  assert_contains "$PAGE" "<td>cache</td><td>NVMe</td>" "a device that is only watched is listed too"
  assert_contains "$PAGE" "frigate 45°C" "what drives the fans"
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

function given_a_test_in_devices_conf() {
  # The [test] section written last wins over the one rescan_extra_devices() wrote
  printf '\n[test]\nenabled = yes\nends = %s\n' "$1" >> "$DEVICES_CONF"
  shift
  local LINE
  for LINE in "$@"; do echo "$LINE" >> "$DEVICES_CONF"; done
}

function test_a_test_nudges_and_holds_single_fans_on_top_of_the_curve() {
  given_the_controller_runs_on_the_r730xd
  given_six_fans
  export EXTRA_DEVICES=true
  given_the_r730xd
  rescan_extra_devices > /dev/null
  given_a_test_in_devices_conf "$(( $(date +%s) + 600 ))" "fan 4 = +20" "fan 6 = 35"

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
  given_a_test_in_devices_conf "$(( $(date +%s) + 600 ))" "fan 1 = -10" "fan 5 = +5"

  local -r OUTPUT=$(run_controller)

  assert_contains "$OUTPUT" "60/65/60/50/55/50" "the bias gives 70/65/60/50/50/50, the test moves fans 1 and 5"
}

function test_a_test_past_its_end_switches_itself_off() {
  export EXTRA_DEVICES=true
  given_the_r730xd
  rescan_extra_devices > /dev/null
  EXTRA_DEVICES_NUMBER_OF_FANS=6
  given_a_test_in_devices_conf "$(( FAKE_NOW - 1 ))" "fan 4 = +20"
  load_devices_conf
  FAN_TEST_ACTIVE=true

  read_fan_test
  compute_per_fan_speeds 50
  compute_extra_devices_comment

  assert_equals "false" "$FAN_TEST_ACTIVE"
  assert_equals "50 50 50 50 50 50" "$EXTRA_DEVICES_FAN_SPEEDS"
  assert_contains "$EXTRA_DEVICES_COMMENT" "Test over, back to normal."
  load_devices_conf
  assert_equals "no" "$FAN_TEST_ENABLED" "written off, so a restart does not bring it back"
}

function test_a_test_switched_on_by_hand_gets_the_default_length() {
  export EXTRA_DEVICES=true
  given_the_r730xd
  rescan_extra_devices > /dev/null
  EXTRA_DEVICES_NUMBER_OF_FANS=6
  given_a_test_in_devices_conf "" "fan 2 = 80" "fan 9 = 50" "fan 3 = fast"
  load_devices_conf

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
  load_devices_conf

  assert_contains "$OUTPUT" "Test on, 15 min left"
  assert_contains "$OUTPUT" "fan 3 +20, fan 4 +20, fan 6 70%"
  assert_equals "yes" "$FAN_TEST_ENABLED"
  assert_equals "+20 +20 70" "${FAN_TEST_FANS[3]} ${FAN_TEST_FANS[4]} ${FAN_TEST_FANS[6]}"
  assert_contains "$(cat "$DEVICES_CONF")" "[device serial:S0M42EC0]" "the devices are kept"

  assert_contains "$(run_fan_setup --test off)" "Test off"
  load_devices_conf
  assert_equals "no" "$FAN_TEST_ENABLED"
  assert_contains "$(run_fan_setup --test)" "No test running"
}

function test_a_bad_fan_test_changes_nothing() {
  export EXTRA_DEVICES=true
  given_the_r730xd
  rescan_extra_devices > /dev/null
  local -r BEFORE=$(cat "$DEVICES_CONF")

  local -r OUTPUT=$(run_fan_setup --test on fan 4 fast for 999)

  assert_contains "$OUTPUT" "Nothing was changed"
  assert_contains "$OUTPUT" "\"fast\" is not a fan value"
  assert_contains "$OUTPUT" "\"999\" is not a test length"
  assert_equals "$BEFORE" "$(cat "$DEVICES_CONF")"
}

function test_the_status_page_shows_a_running_test() {
  given_the_controller_runs_on_the_r730xd
  given_six_fans
  export EXTRA_DEVICES=true
  given_the_r730xd
  rescan_extra_devices > /dev/null
  given_a_test_in_devices_conf "$(( $(date +%s) + 600 ))" "fan 4 = +20"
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
  MAP_COLUMNS=(inlet exhaust frigate cache) MAP_STOPPED=""

  local -r REPORT=$(map_report 6 30 30 8 "1|0 -5 -30 -2" "2|0 -2 -10 -1" "1 2|0 -8 -35 -3")

  assert_contains "$REPORT" "frigate            fans = 1        (-3.0 °C ; the best was -3.5 °C with fans 1-2)"
  assert_contains "$REPORT" "exhaust            no set of fans moved it 1 °C or more"
  assert_contains "$REPORT" "cache              no set of fans moved it 1 °C or more"
  assert_contains "$REPORT" "frigate               -3.0    -1.0    -3.5"
}

function test_fan_test_map_plans_and_runs_through_the_test_switch() {
  given_the_controller_runs_on_the_r730xd
  given_six_fans
  export EXTRA_DEVICES=true IDRAC_HOST=local
  given_the_r730xd
  rescan_extra_devices > /dev/null

  # Every device far below half way to its critical, so the map runs to the end
  sed -i 's/^start .*/start     = 50/; s/^critical .*/critical  = 90/' "$DEVICES_CONF"

  assert_contains "$(run_fan_setup --test map plan)" "18 steps raising fans to 60% for 8 minutes"

  local -r OUTPUT=$(MAP_SAMPLE_SECONDS=60 MAP_SLEEP_SECONDS=0 run_fan_setup --test map step 2 rest 1 settle 2)
  load_devices_conf

  assert_contains "$OUTPUT" "Suggested zones"
  assert_contains "$OUTPUT" "The fans are back to normal."
  assert_equals "no" "$FAN_TEST_ENABLED" "the test switch is left off"
  local -r CSV=$(cat "${DEVICES_CONF%/*}"/fan-map/fan-map-*.csv)
  assert_contains "$CSV" "time,step,fans %,inlet,exhaust,CPU 1,CPU 2,"
  assert_contains "$CSV" ",fans 3-6,30/30/60/60/60/60,"
}

function test_past_half_way_up_the_curve_a_test_no_longer_holds_fans_below_it() {
  given_the_controller_runs_on_the_r730xd
  given_the_cpu_scale
  given_six_fans
  given_the_flex_bay_enabled
  given_a_test_in_devices_conf "$(( $(date +%s) + 600 ))" "fan 1 = 30" "fan 2 = +20"

  local -r OUTPUT=$(run_controller "$CONTROLLER_TEMPERATURE_LINE_PATTERN" 2)

  # frigate at 45°C, half way from 35 to 55, counts as 55°C : half way up the 40 -> 70°C curve, 62%
  assert_contains "$OUTPUT" "62/82/62/62/62/62" "fan 1 is not held at 30% below the curve, fan 2 is still raised"
  assert_contains "$OUTPUT" "past half way up the curve so no fan goes below it"
  assert_equals "0" "$(count_ipmitool_calls_matching "raw 0x30 0x30 0x02 0x00 0x1e")" "fan 1 is never sent 30%"
}

function test_a_fan_map_stops_half_way_to_critical() {
  given_the_controller_runs_on_the_r730xd
  given_six_fans
  export EXTRA_DEVICES=true IDRAC_HOST=local
  given_the_flex_bay_enabled

  # frigate at 45°C is half way from 35 to 55
  local -r OUTPUT=$(MAP_SAMPLE_SECONDS=60 MAP_SLEEP_SECONDS=0 run_fan_setup --test map step 2 rest 1 settle 2)
  load_devices_conf

  assert_contains "$OUTPUT" "Stopped early : frigate at 45°C, half way from its start to its critical"
  assert_equals "no" "$FAN_TEST_ENABLED" "the test switch is left off"
}

# --- fan zones ------------------------------------------------------------------------------------

# Usage : given_zones "[zone a]" "fans = 1 2" ... : appended to DEVICES_CONF, then loaded
function given_zones() {
  mkdir -p "${DEVICES_CONF%/*}"
  local LINE
  for LINE in "$@"; do echo "$LINE" >> "$DEVICES_CONF"; done
  load_devices_conf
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
  assert_contains "$FOUND" "serial:S0M42EC0|hdd|frigate|ST600MM0006|unraid|60||45|13"
  assert_contains "$FOUND" "serial:S0M045B5|hdd|frigate2|ST600MM0006|unraid|60||41|" "a drive with no bay reported has none"
  rescan_extra_devices > /dev/null
  assert_contains "$(cat "$DEVICES_CONF")" "bay                 = 13"
}

function test_zones_survive_a_rescan_and_a_test() {
  given_the_flex_bay_in_its_bays
  given_zones "[zone rear-left]" "fans = 1 2" "bays = 12 13" "devices = cache" "bias = 10"
  rescan_extra_devices > /dev/null
  load_devices_conf
  assert_equals "rear-left|1 2|12 13|cache|10" "${EXTRA_ZONE_NAMES[*]}|${EXTRA_ZONE_FANS[rear-left]}|${EXTRA_ZONE_BAYS[rear-left]}|${EXTRA_ZONE_DEVICES[rear-left]}|${EXTRA_ZONE_BIAS[rear-left]}"
}

function test_a_zone_holds_its_bays_devices_and_cpus() {
  given_the_flex_bay_in_its_bays
  given_six_fans_on_the_curve
  given_zones "[zone rear-left]" "fans = 1-2" "bays = 12 13" "devices = cache i915" "[zone right]" "fans = 4,5" "cpus = 2"

  resolve_fan_zones

  assert_equals "true" "$FAN_ZONES_ACTIVE"
  assert_equals "1 2" "${FAN_ZONE_FANS_OF[rear-left]}" "a range of fans"
  assert_equals "rear-left" "${EXTRA_DEVICE_ZONES[serial:S0M42EC0]}" "frigate, by its bay"
  assert_equals "rear-left" "${EXTRA_DEVICE_ZONES[serial:PHLJ253000192P0BGN]}" "cache, by its name"
  assert_equals "rear-left" "${EXTRA_DEVICE_ZONES[pci:0000:84:00.0]}" "a card, by its name without the address"
  assert_equals "" "${EXTRA_DEVICE_ZONES[serial:ZTN04YY4]:-}" "parity is in no zone"
  assert_equals "right" "${CPU_ZONES[2]}"
}

function test_what_is_wrong_in_a_zone_is_left_out_and_said() {
  given_the_flex_bay_in_its_bays
  given_six_fans_on_the_curve
  given_zones "[zone a]" "fans = 2 9" "devices = nothere" "[zone b]" "fans = 7" "bays = 12" "[zone c]" "fans = 3" "bias = 45"

  resolve_fan_zones

  assert_equals "2" "${FAN_ZONE_FANS_OF[a]}"
  assert_contains "$FAN_ZONE_PROBLEMS_TEXT" "a has no fan 9"
  assert_contains "$FAN_ZONE_PROBLEMS_TEXT" "a names no device nothere"
  assert_contains "$FAN_ZONE_PROBLEMS_TEXT" "b has no fans this server has, its members drive every fan"
  assert_equals "" "${EXTRA_DEVICE_ZONES[serial:S0M045B5]:-}" "frigate2's zone has no fan, so it drives every fan"
  assert_contains "$FAN_ZONE_PROBLEMS_TEXT" "c bias must be 0 to 30"
}

function test_zones_are_off_without_single_fan_control_or_a_curve() {
  given_the_flex_bay_in_its_bays
  given_six_fans_on_the_curve
  given_zones "[zone rear-left]" "fans = 1 2" "bays = 12 13"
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
  given_zones "[zone rear-left]" "fans = 1 2" "bays = 12 13"

  refresh_extra_devices
  compute_temperature_for_the_fan_curve 33
  compute_per_fan_speeds "$(compute_interpolated_fan_speed "$TEMPERATURE_FOR_THE_FAN_CURVE")"

  # frigate at 45°C, half way from 35 to 55, counts as 55°C : 62% on the 40 -> 70°C, 50 -> 75% curve
  assert_equals "33" "$TEMPERATURE_FOR_THE_FAN_CURVE" "the flex bay no longer drives every fan"
  assert_equals "62 62 50 50 50 50" "$EXTRA_DEVICES_FAN_SPEEDS"
  assert_equals "frigate 45°C drives rear-left (fans 1 2)" "$FAN_ZONES_DRIVING"
}

function test_a_cpu_in_a_zone_drives_its_fans_and_the_rest_follow_the_others() {
  given_the_flex_bay_in_its_bays
  given_six_fans_on_the_curve
  given_zones "[zone cpu2]" "fans = 4 5" "cpus = 2"
  DETECTED_CPU_TEMPERATURES=(41 64)

  refresh_extra_devices
  compute_temperature_for_the_fan_curve 64
  compute_per_fan_speeds "$(compute_interpolated_fan_speed "$TEMPERATURE_FOR_THE_FAN_CURVE")"

  # CPU 1 at 41°C runs every fan at 50%, CPU 2 at 64°C asks for 70% on fans 4 and 5 ; frigate, in no zone,
  # still drives every fan at 62%
  assert_equals "55" "$TEMPERATURE_FOR_THE_FAN_CURVE" "frigate, placed at 55°C, is the hottest outside the zones"
  assert_equals "62 62 62 70 70 62" "$EXTRA_DEVICES_FAN_SPEEDS"
  assert_equals "CPU 2 64°C drives cpu2 (fans 4 5)" "$FAN_ZONES_DRIVING"
}

function test_a_zone_bias_replaces_the_side_bias_on_its_fans() {
  given_six_fans_on_the_curve
  given_zones "[zone rear-left]" "fans = 1 2" "bias = 10"
  FAN_SPEED_BIAS_ENABLED=true FAN_SPEED_BIAS_POINTS=(20 15 10 0 0 0)
  resolve_fan_zones
  compute_per_fan_speeds 50
  assert_equals "60 60 60 50 50 50" "$EXTRA_DEVICES_FAN_SPEEDS" "fans 1 and 2 get the zone's 10, fan 3 keeps the side bias"
}

function test_no_fan_runs_more_than_30_points_below_the_fastest() {
  given_six_fans_on_the_curve
  given_zones "[zone hot]" "fans = 1 2"
  resolve_fan_zones
  # shellcheck disable=SC2154 # an associative array declared in extra_devices.sh, keyed by zone name
  FAN_ZONE_SPEED[hot]=95
  compute_per_fan_speeds 50
  assert_equals "95 95 65 65 65 65" "$EXTRA_DEVICES_FAN_SPEEDS"
}

function test_a_missing_device_raises_the_zones_too() {
  given_six_fans_on_the_curve
  given_zones "[zone hot]" "fans = 1 2"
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
  given_zones "[zone rear-left]" "fans = 1 2" "bays = 12 13"

  local -r OUTPUT=$(run_controller "$CONTROLLER_TEMPERATURE_LINE_PATTERN" 2)

  assert_contains "$OUTPUT" "Fan zones: Enabled"
  assert_contains "$OUTPUT" "rear-left: fans 1 2: frigate (bay 13), frigate2 (bay 12)"
  assert_contains "$OUTPUT" "62/62/50/50/50/50"
  assert_contains "$OUTPUT" "frigate 45°C drives rear-left (fans 1 2)."
  assert_contains "$OUTPUT" "User interpolated fan profile (50%)" "the CPUs alone set every fan"
  assert_not_equals "0" "$(count_ipmitool_calls_matching "raw 0x30 0x30 0x02 0x00 0x3e")" "fan 1 at 62%"
  assert_equals "0" "$(count_ipmitool_calls_matching "raw 0x30 0x30 0x02 0x02 ")" "fan 3 is left to the broadcast command"
}

function test_the_status_page_shows_the_zones() {
  given_the_controller_runs_on_the_r730xd
  given_six_fans
  given_the_flex_bay_in_its_bays
  given_zones "[zone rear-left]" "fans = 1 2" "bays = 12 13"
  export STATUS_PAGE="$TEST_TEMPORARY_DIRECTORY/status/fan.html"
  rm -rf "${STATUS_PAGE%/*}"
  mkdir -p "${STATUS_PAGE%/*}"

  run_controller "$CONTROLLER_TEMPERATURE_LINE_PATTERN" 2 > /dev/null

  assert_contains "$(cat "$STATUS_PAGE")" "<tr><td>rear-left</td><td>1 2</td><td>frigate 45°C</td><td>62%</td></tr>"
}

# --- starting from a profile or from nothing, --ai-prompt, --check (fan-setup.sh) --------------------

function given_the_model() {
  mkdir -p "$EXTRA_DEVICES_SYS_ROOT/class/dmi/id"
  echo "$1" > "$EXTRA_DEVICES_SYS_ROOT/class/dmi/id/product_name"
}

function test_the_first_run_offers_the_profile_made_on_this_model() {
  given_the_r730xd
  given_the_model "PowerEdge R730xd"
  given_six_fans

  local -r OUTPUT=$(printf 'y\ny\ny\ny\ny\n' | run_fan_setup)
  load_devices_conf

  assert_contains "$OUTPUT" "Profile dell-r730xd-12lff-flexbay fits this PowerEdge R730xd"
  assert_contains "$OUTPUT" "Group limits and 7 fan zones"
  assert_equals "7" "${#EXTRA_ZONE_NAMES[@]}" "the profile's zones are in devices.conf"
  assert_equals "50 70" "${EXTRA_GROUP_START[nvme]} ${EXTRA_GROUP_CRITICAL[nvme]}" "the group questions came after, with the profile's limits"
  assert_contains "$OUTPUT" "start 50°C, critical 70°C"
}

function test_the_first_run_says_how_to_build_a_profile_when_none_fits() {
  given_the_r730xd
  given_the_model "PowerEdge R640"
  given_six_fans

  local -r OUTPUT=$(printf 'y\ny\ny\ny\ny\n' | run_fan_setup)

  assert_contains "$OUTPUT" "No profile matches this server (PowerEdge R640, 6 fans)."
  assert_contains "$OUTPUT" "fan-setup --ai-prompt"
  assert_contains "$OUTPUT" "fan-test map"
  assert_not_contains "$OUTPUT" "Load its group limits"
}

function test_a_profile_for_another_fan_count_is_not_offered() {
  source "$REPO_ROOT/fan-setup.sh" --source-only 2>/dev/null || true
  PROFILES_SHIPPED="$REPO_ROOT/profiles"

  assert_equals "dell-r730xd-12lff-flexbay" "$(matching_profiles "PowerEdge R730xd" 6)"
  assert_equals "" "$(matching_profiles "PowerEdge R730xd" 4)"
  assert_equals "dell-r730xd-12lff-flexbay" "$(matching_profiles "PowerEdge R730xd" 0)" "an iDRAC that did not answer rules nothing out"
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
  assert_contains "$OUTPUT" "frigate"
  assert_contains "$OUTPUT" "No fan map yet."
  assert_not_contains "$OUTPUT" "S0M42EC0"
  assert_not_contains "$OUTPUT" "PHLJ2530000V2P0BGN"
}

function test_the_check_says_what_is_right_and_what_to_fix() {
  given_the_r730xd
  given_the_model "PowerEdge R730xd"
  given_six_fans
  rescan_extra_devices > /dev/null
  run_fan_setup --load-profile dell-r730xd-12lff-flexbay > /dev/null

  local OUTPUT
  OUTPUT=$(EXTRA_DEVICES=true HIGH_FAN_SPEED=75 FAN_SPEED=30 run_fan_setup --check)

  assert_contains "$OUTPUT" "OK   iDRAC answers and reports 6 fans"
  assert_contains "$OUTPUT" "OK   fan zones:"
  assert_contains "$OUTPUT" "rear-left: fans 1 2, bias +10"
  assert_contains "$OUTPUT" "profiles for this model: dell-r730xd-12lff-flexbay"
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
  load_devices_conf
  assert_contains "$OUTPUT" "OK : fan 1 rose on its own"
  assert_contains "$OUTPUT" "fan 1: 6400 -> 9600 RPM"
  assert_equals "no" "$FAN_TEST_ENABLED" "the test is off afterwards"

  # shellcheck disable=SC2329 # check_fans calls it
  function read_fan_rpms() { echo "6400 6400 6400"; }
  OUTPUT=$(check_fans)
  load_devices_conf
  assert_contains "$OUTPUT" "Fan 1 did not rise on its own"
  assert_equals "no" "$FAN_TEST_ENABLED"
}
