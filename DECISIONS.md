# Fork decisions and changes

This fork (`baddwon/Dell_iDRAC_fan_controller_Docker`, branch `extra-devices`) adds one thing to tigerblue77's controller: **temperatures from drives, NVMe and GPUs can drive the same fan curve as the CPUs**. It also adds a per-fan bias, server profiles and a status page on top of that. This file records every design decision, the reason for it, and what each change touched, so anyone (including upstream) can follow why the code looks the way it does.

Everything here is off unless `EXTRA_DEVICES=true`. With it off, the container behaves exactly like upstream.

## Principles

| Principle | What it means in practice |
| --- | --- |
| **Integration, not improvement** | Hook into tiger's code at as few points as possible. Our code lives in our own files (`extra_devices.sh`, `fan-setup.sh`). Tiger's files only get one-line hooks. Never refactor, restyle or "fix" upstream code. |
| **Kill switch** | `EXTRA_DEVICES=false` (the default) must equal upstream behaviour exactly. Every new setting is ignored without it. Tests prove it. |
| **No new dependencies** | Use only the packages tiger's image already has. The one exception is `nano`, so `fan-setup` can open the settings files. No new host requirements either: no kernel modules, no extra runtimes. |
| **Read-only** | The container only reads `/sys` and Unraid's `/var/local/emhttp` (mapped read-only). It never touches disks directly (no `smartctl`) and needs no extra privileges. |
| **The CPUs keep the last word** | Devices can only raise the fans. A device at its critical temperature hands the fans to Dell's own profile, the same as a hot CPU. |
| **Use tiger's wording and style** | Log lines, comments and tests follow upstream's conventions, including its rule of one command substitution per statement (issue #188). |
| **Design before code** | Each feature's design was agreed in writing before any code was written. |

## Decisions

Dates are when the decision was made (America/Chicago).

### 2026-12-01: fork tiger's controller instead of writing a separate script

- **Problem:** the two SAS drives in the R730xd's rear flex bay ran 41 to 46 °C while the front drives sat at 19 to 25 °C. Tiger's controller only watches the CPUs, so at low fan speeds nothing protected those drives.
- **Rejected:**
  - A standalone script that fights tiger's container for the fans.
  - Moving the recordings to another drive.
- **Chosen:** fork, and make device temperatures an input to tiger's existing curve.

### 2026-12-03: V1 design (EXTRA_DEVICES)

1. **Kill switch:** `EXTRA_DEVICES=false` by default.
2. **Discovery:**
   - Sources:
     - `/sys` for NVMe drives (hwmon temperature plus their published max/critical).
     - `/sys` for GPUs and other PCIe cards that publish a sensor.
     - Unraid's `disks.ini` for SAS/SATA drives, with `*` meaning spun down.
     - Unraid's cached SMART data for a SAS drive's "Drive Trip Temperature".
   - Each device appears once, matched by serial number.
   - The CPUs are left to the iDRAC.
   - **Rejected:** separate fan curves per probe. They were confusing, and they duplicate tiger's curve.
3. **`devices.conf` in `/config`:** written on the first start. A rescan adds new devices as watched-only and marks missing ones, and never deletes anything. It's a plain commented INI file.
4. **Groups:** HDD, NVMe, GPU and other. Limits can be set per group or per device. The default is the lowest limit any member publishes, then a safe default, and the user can override both.
5. **Two points per device, start and critical, mapped onto the CPU curve:**
   - A device at its start counts as the CPU start temperature, and at its critical as the CPU critical.
   - The hottest translated temperature drives tiger's unchanged curve.
6. **Hysteresis:** a rise applies at once. A fall needs 5 minutes steady, then steps down 3 °C at a time.
7. **A missing enabled drive** adds 10% fan per check until it is back or the fans reach 100%.
8. **Logging:** at first, tiger's Comment column only.
9. **Setup:** `docker exec -it <container> fan-setup` asks y/n per group, with `nano` for edits.

### 2026-12-04: a table column per device group

- baddwon chose one column per group (HDD, NVMe, GPU, Other), each showing that group's hottest device.
- The columns appear only with `EXTRA_DEVICES=true`.
- This changed two lines in tiger's `functions.sh`: the header and the row `printf`.

### 2026-12-04: curve for the R730xd

- **Problem:** at tiger's 50% base, flex1 at 39 °C was already well cooled, which was louder than needed.
- **Chosen:** base 30%, top 75%. Start/critical points:

  | Group | Start | Critical |
  | --- | --- | --- |
  | CPUs | 45 °C | 70 °C |
  | HDD | 40 °C | 55 °C |
  | NVMe | 50 °C | 70 °C (the drive's warning point, before it throttles) |
  | GPU | 70 °C | 90 °C |

- These values are in the shipped profile.

### 2026-12-04: per-fan control tested on hardware

- The iDRAC 8 (firmware 2.85) accepts `raw 0x30 0x30 0x02 <fan> <speed>` for single fans. Fan N answers to identifier N - 1.
- Tests with the other fans held at 30%:
  - Fans 1 and 2 at 70% for 10 minutes: flex1 46 → 43 °C and flex2 42 → 39 °C.
  - Fans 5 and 6 at 70%: no change.
- **Concern raised:** uneven neighbouring fans can let air loop back. So the bias is graded, capped at 30 points, and fades out as the server warms.

### 2026-12-04: FAN_SPEED_BIAS, first version

- One number per fan, for example `20,15,10,0,0,0`.
- The bias is full at `FAN_SPEED` and fades to nothing half way up to `HIGH_FAN_SPEED`, so a hot server always runs every fan at one speed, as Dell does.
- It is sent per fan after tiger's all-fans command. If the iDRAC refuses a single-fan command, the bias switches itself off.

### 2026-12-05: bias simplified to amount, side and split

- **Why:** a number per fan is hard to explain and differs per server.
- **Chosen:** `FAN_SPEED_BIAS` (points on the edge fan), `FAN_SPEED_BIAS_SIDE` (`left` = the fan 1 end, or `right`) and `FAN_SPEED_BIAS_SPLIT` (share of fans biased, 50% by default).
- The biased fans ramp from half the bias at the inner fan to the full bias at the edge. With 6 fans, 20, left and 50, that's +20/+15/+10/0/0/0, the same as the first version's example.
- The fan count comes from the iDRAC's fan RPM sensors.
- **Orientation:** left and right are as you face the front of the server, air flowing front to rear. The code only knows fan numbers, so each profile records which side fan 1 is on.
- **Seen live (2026-12-05):** the left side runs cooler, flex1 39 → 38 °C. The right side runs warmer: CPU 2 37 → 41 °C and the GPU 49 → 55 °C. Both stay below their start points.

### 2026-12-05: who would use this

- Tiger's image has about 670,000 Docker Hub pulls across about 108 releases, which suggests low thousands of active installs. The repo has 476 stars and 100 forks.
- The one feature forks keep adding on their own is **GPU temperatures driving the fans**: three separate forks.
- Nobody visible asked for drive temperatures or per-fan control.
- Proxmox users have scattered single-machine scripts, such as spacelama's Perl daemon, and nothing maintained that discovers devices.
- **Conclusion:** device temperatures are the broadly useful part. The bias is niche but cheap. Upstream is the only real way to reach users.

### 2026-12-05: no NVIDIA or drivetemp support for now

- NVIDIA's driver publishes no `/sys` sensor. It would need `nvidia-smi` through the NVIDIA container runtime.
- Plain-Linux SATA drives need the `drivetemp` kernel module.
- Both are new host requirements, so they are parked under "No new dependencies".

### 2026-12-05: server profiles, without a separate repo

- **Rejected:**
  - A community profiles repo with auto-merge: too speculative for the audience.
  - A `FAN_PROFILE` setting that loads values at start. The image sets defaults for tiger's settings, so the controller can't tell "you set this" from "the image did".
- **Chosen:**
  - A profile is one INI file with `[server]` (model, layout, fan count, which side fan 1 is on, notes), `[settings]` (only the curve and bias settings) and `[group ...]` limits. It never holds serials, addresses or passwords.
  - `fan-setup --profiles`, `--save-profile <name>` and `--load-profile <name or file>`.
  - Loading writes the group limits into `devices.conf` and prints the container settings to set in the template.
  - A bad profile is reported in full and changes nothing.
  - Shipped profiles live in `/app/profiles`, saved ones in `/config/profiles`.
  - `PROFILE-GUIDE.md` explains the format and how to find which fans cool what. It includes a prompt you can paste into an AI assistant along with four command outputs to get a profile.
  - The first shipped profile is `dell-r730xd-12lff-flexbay`.

### 2026-12-05: status page as a file, not a web server

- **Chosen:** `STATUS_PAGE=<path>` makes the controller rewrite one self-contained HTML file every check. It shows:
  - The fan profile and per-fan speeds.
  - What is driving the fans.
  - Inlet, CPU and exhaust temperatures.
  - Every device with its state.
  - The last 20 checks.
- The page reloads itself and shows a red banner when it stops being updated. It is written to a temporary file and moved into place, so a reader never sees half a page.
- The container serves nothing: you map the folder into a web server you already run, such as SWAG.
- **Rejected:** a built-in web server. It would be a new package (`busybox httpd`).

### 2026-12-05: stay on bash and tiger's Ubuntu base

- **Rejected:**
  - Switching to Alpine or Arch: every upstream test and hardware fix rests on the current tools, for about 40 MB saved.
  - Rewriting in Go or Python: it would throw away about 700 tests and years of hardware quirks, and end any chance of going upstream.
- **Revisit** only if upstream declines this work and the fork becomes its own project. Go would be the pick then.

### 2026-12-05: map the server before writing zones

- **Problem:** the groups are by type (HDD, NVMe, GPU), but which fans cool a part depends on where it sits. A profile written without a physical map is a guess.
- **Chosen:**
  - A read-only inventory script (`map-server.sh`, kept outside the image for now): model, iDRAC fans and sensors, PCIe slots and cards, NVMe with their PCI parent, drives with controller and bay, Unraid names. Serials are shortened.
  - Bay numbers come from the SAS HBA (`/sys/class/sas_device/*/bay_identifier`), which works without a backplane enclosure (SES). The R730xd's HBA330 exposes none.
  - The manual commands came first, then the script was checked against them.
- **The R730xd, as mapped** (facing the front, fan 1 on the left):

  | Fan | Cools |
  | --- | --- |
  | 1 | rear flex bay and the NVMe carrier above it (riser 3, slot 6) |
  | 2 | flex bay and CPU 1 |
  | 3 | CPU 1 and the Arc (riser 2, slot 4), half under the shroud (measured later : mostly CPU 1) |
  | 4 | the Arc and CPU 2, half under the shroud (measured later : the Arc's main fan, with fan 5) |
  | 5 | CPU 2 |
  | 6 | the ConnectX-3 (riser 1, slot 3), which has no sensor |

  Front bays count down the columns, 3 to a column: 0 to 2 in the left column (top to bottom), then 3 to 5, 6 to 8 and 9 to 11 on the right. Empty bays have fillers. 12 and 13 are the rear flex bay.
- **Correction, same day:** the first write-up said the front bays ran across the rows. The corner bays (0 top left, 11 bottom right) fit either order, so it was a guess. The iDRAC disk Blink (Storage, Physical Disks, Blink) on bays 0, 2, 5 and 11 lit top left, bottom of column 1, bottom of column 2 and bottom right, which only fits columns. Lesson: blink one middle bay before writing a bay order.
- **Measured the same day with `fan-test map`** (13 of 18 steps, base 35%, raised 65%): rear left (flex bay, NVMe) = fans 1 and 2; the GPU = fans 4 and 5 (−10.5 °C together), not 3 and 4 as the photo suggested; CPU 1 = fans 2 and 3; CPU 2 = fans 4 and 5; the front drives moved 2 °C or less with any set (weak hints by column: left column fans 1 and 2, then 2 and 3, 4 and 5, and the right column fans 5 and 6). Raising fans 1 to 3 warmed the GPU and CPU 2 by about 4 °C, which is the cost of the left bias seen that morning.
- The shipped R730xd profile now carries this map: one `fan N` line per fan and a `bays` line in `[server]`, which shows when the profile loads. `PROFILE-GUIDE.md` and its AI prompt ask for the same lines.
- **Then:** fan zones, where a place drives only its own fans. baddwon asked to test the idea first, which led to the fan test and the fan map below, and then to fan zones (2026-12-06).

### 2026-12-05: fan test

- **Problem:** finding which fans cool what meant stopping the controller and sending raw IPMI commands by hand, with nothing to put the fans back if you forgot.
- **Rejected:**
  - A separate test tool or script that takes the fans over. baddwon: the test should modify the running model, not replace it.
  - A test with no end. It would be forgotten.
- **Chosen:**
  - A switch inside extra devices: the `[test]` section of `devices.conf`, read on every check like the rest of the file. `fan N = +X` (or `-X`) nudges what fan N gets from the curve and the bias, `fan N = X` holds it at X%.
  - One command sets it: `fan-test on fan 4 +20 for 30`. `fan-test off` ends it, `fan-test` shows it. `fan-test` is `fan-setup` under another name, so the image gains a link and no new file.
  - A time limit: 30 minutes by default, 240 at most. At the end the controller writes `enabled = no` back, so a restart doesn't bring the test back. A test switched on by hand with no end gets the default.
  - Every log line during a test says "Test on, N min left: ...", and the status page shows a banner.
  - Safety is unchanged: Dell's profile still takes over for a critical device or a hot CPU, and the test only rides on a user profile that was actually applied.
- **Code:** the bias and the test share one per-fan step (`apply_per_fan_speeds`, which replaces `apply_fan_speed_bias` in tiger's loop). The fans are counted once at start for both, and the "Fans %" column now shows whenever the iDRAC reports 2 to 16 fans, not only with a bias.

### 2026-12-05: fan map

- **Problem:** one fan test at a time, watched by hand, is slow, and people writing a profile (or asking an AI to) need the whole picture: which fans cool which device.
- **Rejected:**
  - A separate script that stops the controller and drives the fans itself. baddwon: it belongs in the test feature that's already in this update, not beside it.
  - Learning the map from normal running logs. The fans move together then, so it can't tell one fan from another.
- **Chosen:** `fan-test map`, a series of fan tests run through the same `[test]` section, so the controller keeps the safety rules.
  - Every fan held at 30%, then each fan alone at 60%, then neighbouring pairs, threes and fours. Only neighbours, since a fan's air reaches what is in front of it and beside it. Never every fan at once.
  - 8 minutes per step, 4 minutes back at 30% between steps, 10 minutes to settle first. About 4 hours for 6 fans. All of it can be changed on the command line.
  - Each step is compared with the rest just before it, not with the start, so a room warming through the day doesn't count as cooling.
  - Every reading goes to a CSV in `/config/fan-map/`. The report lists each step's change per device and, for each device, the fewest fans giving at least 3/4 of its best cooling. Less than 1 °C from any set means "leave it to every fan".
  - It stops when a CPU or a device gets half way from its start to its critical temperature, or on `fan-test off`, and always ends with the test switched off.
- **Next:** the report's suggestions are what the fan zones design (still waiting on baddwon's OK) would read.

### 2026-12-05: tests ease off half way up the curve

- **Problem:** a test holds fans at fixed speeds, which pauses the curve between start and critical. Only the critical hand-off to Dell was still active, so during a 4-hour map a drive could sit just under 55 °C with its fans at 30%. baddwon: "we should have put in some safer temps for this test".
- **Chosen:**
  - Past half way up the curve (the temperature it acts on is half way from start to critical), a test can still raise a fan but can't hold one below what the curve and bias give it. The fans ramp as normal, and the comment says why.
  - The map stops at that same half-way point, for any CPU or device, enabled or only watched, because its numbers mean nothing once the fans follow the curve. It reports the steps it finished.
- **Fixed with it:** the map's own limit check ran in a subshell and was never seen. It now sets a global.

### 2026-12-06: fan zones

- **Problem:** every device drove every fan. The fan map showed each hot part has its own fans (the flex bay and NVMe: fans 1 and 2 ; the GPU and CPU 2: fans 4 and 5 ; CPU 1: fans 2 and 3), and the static left bias that stood in for this cost the GPU and CPU 2 about 4 °C all the time.
- **Rejected:**
  - Groups as zones. Groups are by type and set limits ; a place holds several types (the rear left holds SAS drives and NVMe drives), and the front array spans every fan.
  - Zones by PCIe slot number. Reading slots needs `dmidecode`, which tiger's image doesn't have, and baddwon wants no new packages. Cards are named instead ; they rarely move.
- **Chosen** (baddwon chose "Build zones now" on 2026-12-06, after the design of 2026-12-05):
  - `[zone <name>]` sections in `devices.conf` with `fans`, and any of `bays`, `devices`, `cpus`, `bias`. Drives are placed by bay, so a swapped drive stays in its zone ; a rescan records each drive's `bay` from `/sys/class/sas_device` (no backplane enclosure needed).
  - Each zone's hottest member goes on the curve with its own limits, through the same hysteresis ; each fan runs at the highest of the curve and its zones. Whatever is in no zone, CPUs included, drives every fan as before. A fan may be in several zones.
  - A zone's `bias` replaces `FAN_SPEED_BIAS` on its fans, with the same fade.
  - No fan more than 30 points below the fastest (the slow ones are raised), so air doesn't loop back between neighbours.
  - Safety unchanged: critical hands every fan to Dell, a missing device raises every fan (zones too), a test's half-way rule counts zones, and a refused single-fan command switches zones off so every member drives every fan again.
  - What's wrong in a zone (a fan the server doesn't have, an unknown name, a bias over 30) is left out of it, listed at startup and once in the Comment column. The controller never stops over `devices.conf`, which is edited while it runs.
  - Profiles carry zones. Loading one with zones replaces those in `devices.conf`. The R730xd profile has the three tested zones, the four front columns as "likely" (the front drives moved 2 °C or less in the map), and `FAN_SPEED_BIAS = 0` with a bias of 10 on the rear-left zone only.
- **Fixed with it:** news from extra devices (a device or zone starting to drive the fans) was lost when the controller wrote its own comment in the same check, such as on the first check. It now waits for the next check.
- **Changed:** `fan-setup --list` shows a BAY column ; discovery lines gained a ninth field, the bay.

### 2026-12-06: a getting-started path, an Unraid template, a changelog

- **Problem:** every feature had its own README section and tests, but nothing took a new person from install to a tuned server in order, nothing showed every mount and setting together, and nothing said what changed between versions. baddwon: "we need to work on documentation, as well as our startup scripts, and testing, and instructions for people to build this properly".
- **Chosen:**
  - `GETTING-STARTED.md`: eight steps, each with the command and what you should see before going on. It starts in monitoring-only mode, so a new setup can't hurt anything.
  - `unraid/`: a template with every mount and setting, monitoring-only by default, the advanced ones under Show more settings.
  - `CHANGELOG.md`: what changed for users, by date and commit, with upgrade steps. DECISIONS.md keeps the why.
  - `fan-setup` offers a profile on its first run, matched by model (from `/sys/class/dmi/id/product_name`) and fan count (the iDRAC's RPM sensors; a profile that doesn't say, or an iDRAC that doesn't answer, rules nothing out). It comes before the group questions, so they show the profile's limits. When none fits, it prints the two ways to build one. baddwon asked for "guidance of fan-setup for anyone that doesnt have an initial config... using ai or giving them instructions".
  - `fan-setup --ai-prompt`: `profiles/AI-PROMPT.md` followed by the server's facts, so a new person pastes one block instead of five command outputs. It leaves out the device IDs (they hold serial numbers) and `ipmitool fru` (serials too); the model comes from DMI.
  - `fan-setup --check`: read-only, one line per thing the fork depends on, marked OK, `!!` (fix it) or `--` (worth knowing). It reuses `start_fan_zones` with the iDRAC's fan count, so it shows the zones exactly as the controller would take them. `--check fans` is separate because it moves a fan: it goes through the `[test]` section, so the running controller applies it with its usual safety, and it always turns the test off at the end. Comparing fan 1's rise with the others (1000 RPM clear) tells "the iDRAC takes single-fan commands and the controller applies them" from "nothing happened".
  - `tools/map-server.sh`: the read-only host inventory used to map the R730xd, now in the repo and linted. It runs on the host because the container can't see PCIe slot names. It passes the password through `IPMI_PASSWORD` and `-E`, never on a command line.

### 2026-12-06: five small settings files instead of one devices.conf

- **Problem:** `devices.conf` had grown to one long file of `[group]`, `[device]`, `[zone]` and `[test]` sections, around 15 lines per device. It was hard to read, hard to change by hand, and mixed what people set (limits, zones) with what discovery writes (serials, models) and what the controller writes (the test). Zones named devices, so a drive moved to another bay or a replaced card fell out of its zone. Groups were fixed to the four types. baddwon: "we need to significantly rewrite the conf file so its easier to human parse. or maybe we need to seperate into multiple files", then "make sure that we keep the locations within the right zones. so we need that PCI map to always be reliable".
- **Chosen** (agreed with baddwon before any code was written):
  - Five files in `/config`, one job each, each with a comment block at the top saying what every column means:
    - `server.conf`: `[server]` (profile, model, fans), `[fans]` (where each fan sits), `[bays]`, `[slots]` (`slot 6 = 0000:00:02.2 0000:00:02.3`) and `[zones]` (`rear-left = bays 12 13, slot 6`).
    - `groups.conf`: one line per group, `name = use start critical [: model <pattern>]`.
    - `fans.conf`: one line per zone, `name = fans 1 2 [: bias 10]`. baddwon asked for `[zones] # fans : optional bias : what's in front of them` ; what is in front of them is the zone's places in `server.conf`, and a note on the line.
    - `devices.list`: one line per device, `|`-separated columns (name, type, group, bay, port, limit, status, own, id, model, source). baddwon: "I like having the PCI information in there after discovery".
    - `test.state`: the running fan test, the only file the controller writes.
  - Parts of a line are recognised by their keyword (`fans`, `bias`, `model`, `bays`, `slot`, `cpu`), so optional parts can be left out or given in any order.
  - **Zones are places.** A drive is found by its bay, a card by its slot, a CPU by its number, and a name is the fallback for anything else. A slot is the CPU's PCIe root port the card hangs off, taken from the device's `/sys` path (`/pci0000:80/0000:80:02.0/...`). It is the one address that stays put when a card behind a switch or bridge is renumbered, and a card split in two (a dual U.2 carrier) shows one port per half, so a slot can list several.
  - **Slot names come from a profile or `fan-setup slot`, not from the BIOS.** Reading the BIOS slot table needs `dmidecode`, which tiger's image doesn't have (no new packages), and on the R730xd it is wrong anyway: slot 6 shows as `ff:1f.7`. There is no `/sys/bus/pci/slots` on that server either. This is a change from the mock-up, which showed slot names filled in by discovery.
  - **Groups are named by people.** The four type groups always exist (every device starts in its type's), and any other name can be made with `fan-setup group`. The log keeps one column per type, so the table doesn't grow with each new group.
  - **The controller reads only `/config`**, keeps everything in memory, and reads the files again only when one's modification time changes: one `stat` per check. A line that makes no sense (a group with start above critical, a fan that isn't a number, a bias over 30) is left out and named in the log and by `fan-setup check`, instead of being read as a wrong number. Rejected: a second, machine-readable copy of the settings ; parsing five small files on a change is fast enough, and two copies can disagree.
  - **Profiles are layered and only `fan-setup` reads them.** `profiles/<vendor>/<model>/base.conf` holds what every server of a model shares (fans, slots), a layout file holds one build (bays, zones, zone fans, groups, settings) and names its base with `base = <model>`. baddwon: "we have a server profile that contains the base mapping... subprofiles SFF, LFF... layout... groupings". The section of zone fans is called `[zone fans]` in a profile, so it isn't confused with the base's `[fans]` (where each fan sits). Loading a profile replaces the parts it has, keeps groups it doesn't name, and never touches the devices. A saved profile is one file with every section, so it can be shared as is.
  - **Small commands instead of an editor:** `fan-setup show [groups, devices, zones, fans, slots]`, `move <device or bay N> to <group>`, `group <name> yes 40 55 [model X]`, `zone <name> add|remove|fans|bias|delete`, `slot <name> <port or card>`, `forget <device>`. baddwon: "we need a zone listing, a group listing, a device listing, a fan listing... and we need something to move things around". Each checks what it is given and changes nothing when it is wrong. `forget` only drops a device marked missing, because a present one would come back on the next rescan.
  - **The old file is converted once**, on the first start of the new image or the first `fan-setup`: same devices, limits, zones (by name, as before) and test, so the fans run exactly as before. The old file is kept as `devices.conf.converted`. Ports are filled in from discovery, since the old file didn't record them.
  - **Every `fan-setup` command works without `--`**, so the new commands (`show`, `move`, ...) and the old ones (`--check`, `--rescan`) read the same way. The old spellings keep working.
- **Also changed with it:** the log's comment about zones now compares what drives each zone without the temperature, so "flex1 45°C drives rear-left" and "flex1 46°C drives rear-left" are the same news and only the first is logged. `read_trimmed` checks that a file exists before reading it, so a missing `/sys` file no longer prints a shell error.

### 2026-12-09: scope and support, after tiger's answer

- **Problem:** tiger closed the upstream idea as out of scope ([#114](https://github.com/tigerblue77/Dell_iDRAC_fan_controller_Docker/discussions/114)). He called the fork technically sound and now sends users to it, "maintained there and not reviewed here". New visitors land on a README that reads as tiger's, with no word on what was tested or what help to expect. baddwon: write "something that covers the scope and my willingness to support anything more than my own hardware".
- **Chosen:** baddwon then asked for the front of the README to "point to tigers and basically say read all of his first, I am not developing his core tool or taking over", then "layout the scope and purpose of my fork... detail out the design, scope, and functions". So:
  - `README.md` opens with the fork's front page: read tiger's first, no development or takeover of his core tool, then purpose, scope (what was tested, what should work untested, what won't work), support (the R730xd setup only; other hardware, host systems and feature requests aren't supported; pull requests and profiles may be merged as they are), design and a table of functions.
  - Tiger's README follows, unchanged apart from the extra-devices parameter lines, which his tests need next to the others.
  - The extra-devices reference moved out of the middle of his README into `EXTRA-DEVICES.md`.
- PROFILE-GUIDE no longer promises that shared profiles "ship with the next release".
- Also before tiger's answer, drive serials and drive names copied from the real server were removed from the tests and examples, and from the branch history.

## What each change touched

Upstream base: tiger's `85731a2`.

| Commit | Change | Tiger's files touched |
| --- | --- | --- |
| `2f8b92d` | V1: `EXTRA_DEVICES`, discovery, `devices.conf`, `fan-setup`, fork image workflow | `Dell_iDRAC_fan_controller.sh` (hooks), `Dockerfile` (files + `nano`), `README.md`, `.env.example`, `CLAUDE.md` (file map), `NOTICE` (+ nano), `shellcheck.yml` (+ our two scripts) |
| `bdc6cf3` | `fan-setup` opens `nano` with a UTF-8 locale so ° shows | none |
| `45e8db6` | One table column per device group | `functions.sh` (2 lines) |
| `83eaabd` | `FAN_SPEED_BIAS`, first version | `Dell_iDRAC_fan_controller.sh` (2 lines) |
| `500bdf9` | Bias simplified to amount, side and split | none |
| "Add server profiles, STATUS_PAGE and DECISIONS.md" | Server profiles, `PROFILE-GUIDE.md`, `STATUS_PAGE`, this file | `Dell_iDRAC_fan_controller.sh` (2 lines), `Dockerfile` (2 lines) |
| "Add fan-test" | Fan test (`[test]` in `devices.conf`, `fan-test` command), `fan-test map`, the per-fan step shared with the bias, the server map in the R730xd profile | `Dell_iDRAC_fan_controller.sh` (the bias hook renamed, 2 lines), `Dockerfile` (the `fan-test` link, 1 line) |
| "Fan tests ease off half way up the curve" | The half-way rule for tests and the fan map | none |
| "Front bays count down the columns" | The R730xd bay order corrected after an iDRAC disk Blink | none |
| "Add fan zones" | `[zone]` sections, drive bays, zone speeds and bias, the 30-point gap, profiles with zones, the R730xd zones | `README.md` only (docs). No change to tiger's scripts : zones work through the existing hooks |

| "Five settings files" | `server.conf`, `groups.conf`, `fans.conf`, `devices.list`, `test.state` replace `devices.conf` (converted once) ; zones by place, slots by PCIe root port ; named groups ; layered profiles ; `fan-setup show`, `move`, `group`, `zone`, `slot`, `forget` ; the quieter zone comment | `README.md`, `CLAUDE.md` (docs), `Dockerfile` (the comment on `nano`). No change to tiger's scripts |
| "Fork front page" | README opens with the fork's purpose, scope, support, design and functions, then tiger's README ; extra-devices reference moved to `EXTRA-DEVICES.md` ; drive serials and names in tests made up | `README.md` only (docs). No change to tiger's scripts |

In total, tiger's two scripts carry a few dozen added lines, all of them hooks that do nothing with `EXTRA_DEVICES` off. Everything else is in our own files.

## Parked

- **Confirming the front zones:** a second fan map with the front drives spun up (spin-down set to Never) and longer steps, e.g. `fan-test map base 35 step 15`, overnight.
- **Light load during a fan map** (baddwon, 2026-12-05): a little steady heat from the CPUs, GPU, memory and drives, and drives kept spun up, so idle parts and spun-down drives give the map real numbers. It can't come from the container, which only reads (no disk access, no extra privileges), so it would be a host-side companion the guide tells people to run alongside the map. Needs a design pass.
- **NVIDIA and `drivetemp`:** see above.
- **Offering this upstream:** open an issue on tiger's repo first to ask whether it's wanted.
