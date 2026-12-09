# Extra devices : the reference

New to this? [GETTING-STARTED.md](GETTING-STARTED.md) takes you from install to fan zones step by step, and on Unraid the template in [`unraid/`](unraid/README.md) sets it all up. This file is the reference for the fork. For the controller itself (install, iDRAC, parameters, troubleshooting), see [tigerblue77's README](README.md#tiger-readme) first, and for what this fork is, see the [top of the README](README.md). What changed between versions is in [CHANGELOG.md](CHANGELOG.md).

Off by default. With `EXTRA_DEVICES=true` the container also reads the temperature of other devices and lets the hottest one, measured against its own limits, drive the same fan curve the CPUs drive. There is still **one fan curve**: each device has a **start** and a **critical** temperature, the same two points as `CPU_TEMPERATURE_THRESHOLD_TO_START_LINE_INTERPOLATION` and `CPU_TEMPERATURE_THRESHOLD`, and a device halfway between its own two points moves the fans exactly as a CPU halfway between the CPU points would. The CPU always has the last word: whichever is hotter on that scale wins.

- A device above its **critical** temperature hands the fans back to Dell's default profile, exactly like an overheating CPU, and shows in the Comment column.
- Fans come down slowly: a rise is applied at once, a fall waits 5 minutes and then drops 3°C at a time.
- An enabled device that disappears (a pulled or failed drive) raises the fan speed by 10% every check until it comes back or the fans reach 100%.
- Without `HIGH_FAN_SPEED` there is no curve, so devices can only trigger the critical fallback.

## What it can see

| Device | Where the temperature comes from | Needs |
| --- | --- | --- |
| NVMe drives | `/sys` (hwmon) | nothing extra |
| GPUs and other PCIe cards with a sensor | `/sys` (hwmon) | nothing extra |
| Hard drives and SAS drives | Unraid's own disk readings | Unraid, and the path below |

Docker hides SATA and SAS drive temperatures from containers, so hard drives are only read on **Unraid**, from the file Unraid already keeps up to date. Map it read-only:

```
-v /var/local/emhttp:/unraid/emhttp:ro
```

A spun-down drive is treated as idle. A reading older than 5 minutes is treated as missing.

In network mode, extra devices are only used when the container can prove it is running on the server it controls (the same serial number check `CPU_TEMPERATURE_SOURCE` uses). Otherwise they are switched off and the startup log says why.

## First boot

1. Map a folder to `/config` (for example `-v /mnt/user/appdata/dell_idrac_fan_controller:/config`) and set `EXTRA_DEVICES=true`.
2. Start the container. It finds your devices and writes the [settings files](#the-settings-files) to `/config`, with every group **disabled**. Nothing changes yet.
3. Run the setup. It offers a [profile](#server-profiles) made for your server if there is one, then asks y/n for each group:

   ```
   docker exec -it <container> fan-setup
   ```

   Answering n offers to open `groups.conf` in `nano`, so you can change the limits.

The controller reads the files again by itself whenever one changes. No restart is needed.

## The settings files

Five plain files in `/config`, each with comments at the top saying what every column means. Change them with the [fan-setup commands](#commands) or in any editor.

| File | What it holds | Written by |
| --- | --- | --- |
| `server.conf` | The server: where each fan sits, the drive bays, the PCIe slots (by the CPU port each one hangs off) and the **zones** (places that share an air lane) | a profile, `fan-setup slot`, `fan-setup zone` |
| `groups.conf` | How hot each group of devices may get, one line per group | `fan-setup`, `fan-setup group` |
| `fans.conf` | Which fans each zone drives, and its bias, one line per zone | a profile, `fan-setup zone` |
| `devices.list` | Every device found, one line each, with its group, bay, port and any settings of its own | `fan-setup`, rescans, `fan-setup move` |
| `test.state` | A running [fan test](#fan-test) | `fan-test` |

**groups.conf**: every device starts in the group named after its type (`hdd`, `nvme`, `gpu`, `other`), and you can add your own. A type's limits default to the lowest limit any of its devices publishes (for example a SAS drive's "Drive Trip Temperature").

```
[groups]
hdd     = yes  40  55
nvme    = yes  50  70      # Intel P4510 : warning 70, critical 79
flexbay = yes  38  50 : model ST600*
```

The columns are: use (`yes` raises the fans, `no` only watches), start °C, critical °C, and optionally `: model <pattern>` so new devices of that model join the group on a rescan.

**devices.list**: one line per device, written by `fan-setup`. A rescan adds new devices, marks removed ones `missing` (never deletes them) and keeps everything you set. The `own` column holds settings for one device instead of its group's, such as `enabled=no` or `critical=50`.

```
# name   | type | group   | bay | port         | limit | status  | own         | id              | model       | source
flex1    | hdd  | flexbay |  13 |              |    60 | present |             | serial:TESTSAS1 | ST600MM0006 | unraid
cache    | nvme | nvme    |     | 0000:00:02.3 |    79 | present |             | serial:TEST...  | INTEL SS... | hwmon
```

**An old `devices.conf`** (from earlier versions of this fork) is converted on the first start: same devices, limits, zones and test, so the fans run exactly as before. The old file is kept as `devices.conf.converted`.

## Fan speed bias

Every fan normally runs at the speed the curve picks. A fan speed bias lets the fans at one end of the chassis run faster while the server is cool, for a hot spot the CPUs don't cover, such as the R730xd's rear flex bay:

```
-e FAN_SPEED_BIAS=20 -e FAN_SPEED_BIAS_SIDE=left -e FAN_SPEED_BIAS_SPLIT=50
```

- **Sides**: left and right are as you face the front of the server, with air flowing from front to rear. The controller only knows fan numbers, so `left` means the fan 1 end and `right` the end with the highest fan number. On most servers fan 1 is on the left, but check yours: set two fans higher with the bias and watch which temperatures drop. Each server profile records which side fan 1 is on.
- **Spread**: `FAN_SPEED_BIAS_SPLIT` of the fans get a bias (rounded to the nearest fan, at least one). The edge fan gets the whole `FAN_SPEED_BIAS`, and the bias steps down to half of it on the innermost biased fan, so neighbouring fans stay close and the slower ones don't let air loop back. With 6 fans, the example above gives fans 1 to 6 +20, +15, +10, +0, +0, +0. The number of fans is read from the iDRAC's fan sensors at start.
- **Fade**: the bias is whole at `FAN_SPEED` and fades out to none half way up to `HIGH_FAN_SPEED`. A hot server runs every fan at one speed, as Dell's own profile does. With `FAN_SPEED=30` and `HIGH_FAN_SPEED=75`, the example gives 50/45/40/30/30/30% at rest, about 51/49/46/41/41/41% at 41%, and one speed for all from 53%.
- No fan is ever set below the curve. Dell's default profile and the missing-device boost are unchanged.
- The table gains a "Fans %" column with the speed each fan was given. If the iDRAC refuses to set a fan on its own, the bias switches itself off and every fan follows the curve.

## Fan zones

By default every device drives every fan. A **zone** is a place in the server that a few fans cool, so a hot part raises only the fans in front of it. Its places go in `server.conf` and its fans in `fans.conf` (or both come from a profile):

```
# server.conf
[slots]
slot 6 = 0000:00:02.2 0000:00:02.3    # riser 3, CPU 1

[zones]
rear-left    = bays 12 13, slot 6     # drives by bay, cards by slot, CPUs by number, anything else by name
right-middle = slot 4, cpu 2

# fans.conf
[zones]
rear-left    = fans 1 2 : bias 10     # the zone's fans, as the iDRAC numbers them ; the bias is optional
right-middle = fans 4 5
```

The same with commands:

```
docker exec <container> fan-setup slot 6 cache cache2              # slot 6 is where these cards are
docker exec <container> fan-setup zone rear-left add bays 12 13 slot 6
docker exec <container> fan-setup zone rear-left fans 1 2
docker exec <container> fan-setup zone rear-left bias 10
docker exec <container> fan-setup show zones                       # what each zone holds now
```

- Each zone takes its hottest member, places it on the curve with that member's own start and critical (the same way as any device), and asks for that speed on its fans. Every fan runs at the **highest** of the curve and of each zone it belongs to. A fan can be in several zones.
- Whatever is in no zone, CPUs included, drives every fan, exactly as without zones.
- **Places, not names**: a zone holds places, so a drive or card moved to another bay or slot moves to that place's zone on the next rescan, and a new drive in a zoned bay is covered at once. A device name works too, for something with no bay or slot.
- **Bays** come from `/sys/class/sas_device`, which works without a backplane enclosure. To check how the numbers sit on the front, blink a few drives from the iDRAC (Storage, Physical Disks, Blink), including one in the middle.
- **Slots** are known by the CPU port (PCIe root port) a card hangs off, which `fan-setup show slots` lists for every card found. The container can't read the slot names from the BIOS (that needs `dmidecode`, which the image doesn't have, and the BIOS table is wrong on some servers anyway), so a slot gets its name from a profile or from `fan-setup slot <name> <port or card>`.
- A zone's `bias` replaces `FAN_SPEED_BIAS` on its fans, with the same fade. Fans in no biased zone keep `FAN_SPEED_BIAS`.
- Unchanged: a device at its critical temperature or a hot CPU hands every fan to Dell, a missing device raises every fan, and a hot zone still ramps through the same hysteresis.
- **No fan runs more than 30 points below the fastest one.** The slower fans are raised to close the gap, so the slow ones don't let air loop back.
- The Comment column says when a zone starts or stops asking for more than the curve gives every fan, e.g. "flex1 45°C drives rear-left (fans 1 2).". It doesn't repeat it when the temperature only moves a degree. The startup log lists each zone and what is in it. The status page has a zones table.
- Zones need `HIGH_FAN_SPEED` (a curve) and an iDRAC that sets single fans. If the iDRAC refuses a single-fan command, zones switch off and every device drives every fan again. A line that doesn't fit the server (a fan it doesn't have, a slot not named in `server.conf`, a bias over 30) is left out and named in the log and by `fan-setup check`.
- To find your zones, run a [fan map](#fan-map).

## Fan test

To see what one fan does for a hot part, change it for a while without stopping the controller. The test goes on top of the curve, the zones and the bias, and ends on its own:

```
docker exec <container> fan-test on fan 4 +20 for 30      # fan 4 gets 20 points more, for 30 minutes
docker exec <container> fan-test on fan 3-4 70 for 15     # fans 3 and 4 held at 70%, for 15 minutes
docker exec <container> fan-test on fan 1 -10 fan 6 +10   # several fans at once (30 minutes if "for" is left out)
docker exec <container> fan-test                          # what is running, and how long is left
docker exec <container> fan-test off                      # end it now
```

- `+X` adds X points to what the fan would get, `-X` takes X off, a plain number holds the fan at that speed. A test lasts 1 to 240 minutes.
- It is kept in `/config/test.state`, so the controller picks it up on its next check. When it ends, the controller switches it off there and goes back to normal, so a restart doesn't bring it back.
- During a test, the log's Comment column reads "Test on, N min left: ..." on every check (except one where the controller has its own news), the "Fans %" column shows what each fan got, and the status page shows a banner. The check after it ends says "Test over, back to normal."
- Past half way up the curve (half way from start to critical, for a CPU or any enabled device), a test can still raise a fan but no longer hold one below the curve, so the fans ramp up as they normally would. The comment says so.
- Safety doesn't change: a device at its critical temperature or a hot CPU hands the fans to Dell, test or not. Only with `EXTRA_DEVICES=true`, and only on a server whose iDRAC sets single fans (the same as the bias).

### Fan map

`fan-test map` runs a whole series of tests on its own, to find which fans cool which device. It holds every fan at 30%, then raises each fan alone to 60%, then neighbouring pairs, threes and fours, for 8 minutes each with 4 minutes back at 30% in between. That's 18 steps and about 4 hours on a 6-fan server, so start it detached and leave it:

```
docker exec <container> fan-test map plan      # what it would do, and how long, without starting
docker exec -d <container> fan-test map        # start it in the background
docker exec <container> fan-test off           # stop it early
```

- Every 30 seconds it logs inlet, exhaust, the CPUs and every device in `devices.list` to `/config/fan-map/fan-map-<date>.csv`.
- At the end it writes `/config/fan-map/fan-map-<date>.txt`: how far each reading moved in each step against the rest just before it (so a room warming up doesn't count), and for each device the fewest fans that gave at least 3/4 of its best cooling. Those are the fans for the zone that device's place belongs to, what goes in a profile, and what an AI assistant needs to write one (see [PROFILE-GUIDE.md](PROFILE-GUIDE.md)).
- `base`, `boost`, `step`, `rest` and `settle` change the plan, e.g. `fan-test map step 15` for slow-changing spinning drives.
- It works through the same `test.state`, so the controller stays in charge of safety. It stops on its own, with the steps it finished in the report, as soon as a CPU or any device gets half way from its start to its critical temperature (57 °C for CPUs on a 45 to 70 °C curve, 47 °C for drives at 40 to 55 °C). It always ends with the fans back to normal.

## Status page

For a view of the fans without reading logs, set `STATUS_PAGE` and the controller rewrites one HTML file every check: the fan profile and speed, each fan's speed with the zones, the bias or a running test, what is driving the fans, inlet, CPU and exhaust temperatures, every device with its temperature, start, critical and state, each zone with its hottest member and the speed it asks for, and the last 20 checks. The page reloads itself and turns red if it stops being updated.

The container doesn't serve it. Map a folder into the container and point a web server you already run at the same folder, for example with SWAG:

```
-e STATUS_PAGE=/status/fan.html -v /mnt/user/appdata/swag/www/fan:/status
```

Then open `https://<your SWAG site>/fan/fan.html`. You can also open the file straight from the share in a browser.

## Server profiles

A profile is a shareable, tested setup for one kind of server: where its fans sit, its slots and bays, its zones and their fans, the group limits and the container settings, with notes on what was tested. It never holds a serial number. The ones in the image come in two layers, so a model's facts are written once:

```
profiles/dell/r730xd/base.conf             every R730xd : the fans and the slots
profiles/dell/r730xd/12lff-flexbay.conf    one build of it : bays, zones, zone fans, groups, settings
```

On its first run, `fan-setup` offers any profile made on the same model with the same number of fans, and says how to build one when there is none. Loading one (`fan-setup load-profile dell/r730xd/12lff-flexbay`, or just `12lff-flexbay`) checks every line, then copies it into `server.conf`, `groups.conf` and `fans.conf`, and prints the container settings to put in your template. The controller only ever reads the files in `/config`. Save your own with `fan-setup save-profile <name>`: one file in `/config/profiles/` with every section. [PROFILE-GUIDE.md](PROFILE-GUIDE.md) explains the format, how to find which fans cool what, and has a prompt you can paste into an AI assistant to have it write a profile for your server.

## Commands

`--` in front of a command is optional (`fan-setup --check` and `fan-setup check` are the same).

| Command | What it does |
| --- | --- |
| `docker exec -it <container> fan-setup` | Interactive setup: find devices, offer a profile, y/n per group |
| `docker exec <container> fan-setup show [groups, devices, zones, fans or slots]` | The setup as tables: each group and its devices, each device with its place, temperature, limits and zone, each zone and what is in it, each fan and the zones that drive it, each slot and the cards in it |
| `docker exec <container> fan-setup move <device or bay N> [...] to <group>` | Put devices in another group, e.g. `move bays 0-3 to array2` |
| `docker exec <container> fan-setup group <name> yes <start> <critical> [model <pattern>]` | Make or change a group. `group <name> no` stops it raising the fans, `group <name> delete` removes it (its devices go back to their type's group) |
| `docker exec <container> fan-setup zone <name> add <places>` | Add places to a zone, e.g. `add bays 12 13 slot 6`. Also `remove <places>`, `fans <numbers>`, `bias <points>` and `delete` |
| `docker exec <container> fan-setup slot <name> <port or card> [...]` | Name the slot a port belongs to, e.g. `slot 4 0000:80:02.0` or `slot 6 cache cache2`. `slot <name> delete` removes it |
| `docker exec <container> fan-setup forget <device>` | Remove a device marked missing from `devices.list` |
| `docker exec <container> fan-setup list` | Every device found right now, with its temperature, published limit, bay and port. Changes nothing |
| `docker exec <container> fan-setup rescan` | Add new devices to `devices.list`, mark missing ones, update bays and ports. Your settings are kept |
| `docker exec <container> fan-setup check` | Check the setup line by line (iDRAC, settings, Unraid readings, files, devices, bays, slots, zones, profiles) and say what to fix. Changes nothing |
| `docker exec <container> fan-setup check fans` | Raise fan 1 for 2 minutes through the running controller and report whether it rose on its own, which zones, the bias and fan tests need |
| `docker exec <container> fan-setup ai-prompt` | Print a prompt for an AI assistant, with this server's fans, sensors, devices and settings files (no serial numbers), to have it write a profile |
| `docker exec <container> fan-setup profiles` | List the profiles you saved and the ones in the image |
| `docker exec <container> fan-setup save-profile <name>` | Save your setup as a profile in `/config/profiles/` |
| `docker exec <container> fan-setup load-profile <name>` | Copy a profile into the settings files, and print its container settings |
| `docker exec <container> fan-test on fan <N> <+X, -X or X> [for <minutes>]` | Nudge or hold single fans for a while, on top of the curve. See [Fan test](#fan-test) |
| `docker exec <container> fan-test off` | End a fan test (or a fan map) now |
| `docker exec -d <container> fan-test map` | Find which fans cool which device, unattended, in about 4 hours. See [Fan map](#fan-map) |
