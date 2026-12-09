# Changelog : the extra-devices fork

What changed in this fork of tigerblue77's controller, newest first, on the `extra-devices` branch and its image `ghcr.io/baddwon/dell_idrac_fan_controller:extra-devices`. Why each change was made is in [DECISIONS.md](DECISIONS.md). The stock controller's own history is in its GitHub releases.

**Upgrading** means: pull the image, recreate the container. Anything else an entry needs is under **To upgrade**.

## Unreleased : scope and support

### Changed
- **The README is now the fork's front page.** It says to read tiger's controller first, and that this fork doesn't develop or take over his core tool. It then sets out the fork's purpose, scope, support, design and functions. Tiger's README follows, as he wrote it. Tiger closed the upstream idea as out of scope in [#114](https://github.com/tigerblue77/Dell_iDRAC_fan_controller_Docker/discussions/114) and points users here.
- **The extra-devices reference moved to [EXTRA-DEVICES.md](EXTRA-DEVICES.md)**, so the fork's docs and tiger's no longer interleave. Links into it from the other documents were updated.
- Drive serial numbers and drive names in the tests and examples are now made up.

## 2026-12-06 : tidier fan-setup output

### Fixed
- `fan-setup show devices`: the name column is as wide as the longest name (a GPU's name carries its PCI address), and temperatures line up whether a device shows °C or "idle".
- `fan-setup load-profile` says which `[tested]` lines are about the model (`base.conf`) and which about the layout, instead of printing "by" and "notes" twice.

## 2026-12-06 : simpler settings files

### Changed
- **The settings are five plain files instead of one `devices.conf`**, each with comments at the top saying what every column means: `server.conf` (fans, bays, slots, zones), `groups.conf` (one line per group: `hdd = yes 40 55`), `fans.conf` (one line per zone: `rear-left = fans 1 2 : bias 10`), `devices.list` (one line per device) and `test.state` (a running fan test). See [The settings files](EXTRA-DEVICES.md#the-settings-files). The controller keeps them in memory and reads them again only when one changes. A line that makes no sense is left out and named in the log and by `fan-setup check`, instead of being read as a wrong number.
- **Zones are places**: `rear-left = bays 12 13, slot 6, cpu 1` in `server.conf`. A card is found by its **slot**, through the CPU port (PCIe root port) it hangs off, which discovery now records for every card. A drive or card moved to another bay or slot moves to that place's zone on the next rescan. Device names still work for anything with no bay or slot.
- **Groups have names of your own**: `fan-setup group array2 yes 38 50`, then `fan-setup move bays 0-3 to array2`. `: model ST600*` in a group's line puts new devices of that model in it on a rescan. `hdd`, `nvme`, `gpu` and `other` always exist, and the log's group columns stay one per type.
- **Profiles have two layers**: `profiles/<vendor>/<model>/base.conf` (what every server of a model shares: fans and slots) and a layout file per build (bays, zones, zone fans, groups, settings). The R730xd profile is now `dell/r730xd/12lff-flexbay` (or just `12lff-flexbay`). Loading a profile copies it into the settings files, keeping any group it doesn't name. A saved profile is one file with every section. See [PROFILE-GUIDE.md](PROFILE-GUIDE.md).
- The log's Comment column names what drives a zone only when that changes, not each time its temperature moves a degree.
- The fan map report suggests fans for each place, in the `fan-setup zone` form.
- Every `fan-setup` command works with or without `--` (`fan-setup check` is `fan-setup --check`).

### Added
- `fan-setup show [groups, devices, zones, fans or slots]`: the whole setup as tables, with each device's place, temperature, limits and zone, and each card's slot or port.
- `fan-setup move`, `group`, `zone`, `slot` and `forget`: change the settings files without an editor. Each one checks what it is given and changes nothing when it is wrong.
- [GETTING-STARTED.md](GETTING-STARTED.md): a step-by-step path from install to fan zones, with what you should see at each step.
- An Unraid template, [`unraid/`](unraid/README.md), that starts in monitoring-only mode.
- This changelog.
- `fan-setup` offers a matching profile on its first run (same model and fan count), and says how to build one when none fits.
- `fan-setup check`: a read-only check of the setup, line by line, with what to fix. `fan-setup check fans` raises fan 1 for 2 minutes to prove single fans can be set.
- `fan-setup ai-prompt`: one block to paste into an AI assistant, with this server's fans, sensors, devices and settings files (no serial numbers), to have it write a profile.
- [`tools/map-server.sh`](tools/map-server.sh): a read-only inventory of the host (slots, cards, drives and bays) for writing a profile.

### To upgrade
- Nothing to do: on its first start the new image converts `devices.conf` into the new files, with the same devices, limits, zones and test, so the fans run exactly as before. The old file is kept as `devices.conf.converted`, and the log says so.
- Then, to have zones by place: `docker exec <container> fan-setup rescan` (records each card's port) and either `fan-setup load-profile <name>` or `fan-setup slot <name> <card>` plus `fan-setup zone <name> add slot <name>`. Check with `fan-setup show zones`.
- Scripts calling `fan-setup --load-profile dell-r730xd-12lff-flexbay` need the new name, `dell/r730xd/12lff-flexbay`.
- A profile you saved with an earlier version is in the old format (`[group hdd]`, `[zone ...]`) and won't load: load the shipped one or rebuild your setup, then `fan-setup save-profile <name>` again.
- The slot names can't be read from the BIOS inside the container (no `dmidecode` in the image, and the BIOS table is wrong for some slots on the R730xd), so they come from a profile or `fan-setup slot`.

## 2026-12-06 : fan zones

### Added
- **Fan zones** (`234f032`): `[zone <name>]` sections in `devices.conf` name some fans and what sits in front of them (drive bays, devices, CPUs). A zone's hottest member raises only the zone's fans, and anything in no zone drives every fan as before. A zone can carry its own bias. No fan runs more than 30 points below the fastest. See [Fan zones](EXTRA-DEVICES.md#fan-zones).
- Drive bays: a rescan records each drive's `bay` from its SAS controller, and `fan-setup --list` shows a BAY column.
- Profiles carry zones. Loading a profile with zones replaces the zones in `devices.conf`.
- The status page has a zones table.

### Changed
- The R730xd profile uses zones from its fan map, and sets `FAN_SPEED_BIAS = 0`. Only its rear-left zone keeps a bias (10).

### Fixed
- A note from extra devices (such as a device starting to drive the fans) was lost when the controller wrote its own comment on the same check. It now shows on the next check.

### To upgrade
- `docker exec <container> fan-setup --rescan`, so `devices.conf` gets each drive's bay.
- R730xd with the shipped profile: `fan-setup --load-profile dell-r730xd-12lff-flexbay`, then recreate the container with `FAN_SPEED_BIAS=0` (and without `FAN_SPEED_BIAS_SIDE` and `FAN_SPEED_BIAS_SPLIT`).

## 2026-12-05 : fan tests, fan map, profiles, status page

### Added
- **Fan test** (`6b3edfb`): `fan-test on fan 4 +20 for 30` nudges or holds single fans on top of the curve, and ends on its own. `fan-test off` ends it now.
- **Fan map** (`6b3edfb`): `fan-test map` raises fans one by one, then in neighbouring sets, for about 4 hours, and reports which fans cool each device.
- **Server profiles** (`9c5bc13`): `fan-setup --profiles`, `--save-profile` and `--load-profile`, the shipped `dell-r730xd-12lff-flexbay` profile, and [PROFILE-GUIDE.md](PROFILE-GUIDE.md) with an AI prompt.
- **Status page** (`9c5bc13`): `STATUS_PAGE=<file>` rewrites a self-refreshing HTML page every check.
- [DECISIONS.md](DECISIONS.md) (`9c5bc13`).
- **Fan speed bias** (`83eaabd`, simplified in `500bdf9`): `FAN_SPEED_BIAS`, `FAN_SPEED_BIAS_SIDE` and `FAN_SPEED_BIAS_SPLIT` run one end of the chassis faster while cool, fading out half way up the curve.
- One temperature column per device group in the log (`45e8db6`).

### Changed
- Fan tests ease off half way up the curve: past half way from start to critical, a test can no longer hold a fan below the curve, and the fan map stops (`edbd054`).
- The R730xd profile holds the fan map's measured results (`59f8b62`) and the front bay order, which counts down the columns (`d8a7b52`).

### To upgrade
- `FAN_SPEED_BIAS` takes one number now (`500bdf9`). The first version's list of numbers per fan (`20,15,10,0,0,0`) stops the container with an error: use `FAN_SPEED_BIAS=20` with `FAN_SPEED_BIAS_SIDE` and `FAN_SPEED_BIAS_SPLIT`.

## 2026-12-04 : extra devices

### Added
- **Extra devices** (`2f8b92d`): with `EXTRA_DEVICES=true`, drives (on Unraid), NVMe drives and GPUs drive the same fan curve as the CPUs, each against its own start and critical temperatures. A device at critical hands the fans to Dell. Fans come down slowly. A missing device raises the fans. `devices.conf` and `fan-setup` set it up. `EXTRA_DEVICES=false`, the default, is the stock controller unchanged.

### Fixed
- `fan-setup` opens `nano` with a UTF-8 locale, so ° shows (`bdc6cf3`).
