# Fan profile guide

A **fan profile** is a tested fan setup for one kind of server, in plain text files: where its fans sit, its PCIe slots and drive bays, its fan zones (which fans cool which place), the temperature limits for drives, NVMe and GPUs, and the container settings. You can save yours, load someone else's, or have an AI assistant write one for you.

Profiles only work with `EXTRA_DEVICES=true`. They never hold serial numbers, passwords or addresses, so they are safe to share.

## Orientation

**Left and right are as you face the front of the server**, with air flowing from the front to the rear.

The controller only knows fan numbers. Zones name fans by number, and `FAN_SPEED_BIAS_SIDE=left` means "the fan 1 end", so every profile says where each fan sits. On most Dell rack servers fan 1 is on the left, but check yours (see [Starting from nothing](#starting-from-nothing)).

## How profiles are used

Only `fan-setup` reads profiles. Loading one checks every line, then copies it into the settings files in `/config`, which are what the controller reads:

| Profile section | Goes to | Holds |
| --- | --- | --- |
| `[server]` | `server.conf` (model, fans, the profile's name) | what the server is |
| `[fans]` | `server.conf` | where each fan sits |
| `[slots]` | `server.conf` | the CPU port (PCIe root port) behind each slot |
| `[bays]` | `server.conf` | the drive bays and how they are numbered |
| `[zones]` | `server.conf` | places that share an air lane: bays, slots, CPUs |
| `[zone fans]` | `fans.conf` | the fans of each zone, and its bias |
| `[groups]` | `groups.conf` | temperature limits per group of devices |
| `[settings]` | printed, for your container template | the curve and the bias |
| `[tested]` | printed | who tested what |

A section the profile has replaces that part of the files; one it leaves out is kept as it was. Groups it doesn't name are kept, so your own groups survive a profile load. Devices (`devices.list`) are never touched. A loaded profile takes effect on the next check. Its `[settings]` are container settings, so put them in your template (or `docker run -e ...`) and recreate the container: a profile can't change them from inside the container. A bad profile changes nothing and says what is wrong.

## Commands

| Command | What it does |
| --- | --- |
| `docker exec <container> fan-setup profiles` | List the profiles you saved and the ones that come with the image |
| `docker exec <container> fan-setup load-profile <name or file>` | Check a profile and copy it into the settings files, then print the settings for your container template |
| `docker exec <container> fan-setup save-profile <name>` | Save your current setup to `/config/profiles/<name>.conf`, one file with every section |
| `docker exec <container> fan-setup show` | Your setup now, as tables: groups, devices with their place and zone, zones, fans and slots |
| `docker exec <container> fan-setup slot <name> <port or card>` and `fan-setup zone <name> ...` | Name slots and build zones, see the [README](README.md#fan-zones) |
| `docker exec <container> fan-test on fan <N> <+X or X> for <minutes>` | Nudge or hold single fans for a while, to find which fans cool what |
| `docker exec -d <container> fan-test map` | Test every fan and neighbouring set of fans on its own, and report which fans cool which device |
| `docker exec <container> fan-setup check` | Check what the container sees and what is set up. `check fans` also proves single fans can be set |
| `docker exec <container> fan-setup ai-prompt` | Print a prompt for an AI assistant with your server's details filled in |

A profile's name is its path under `profiles/` without `.conf` (`dell/r730xd/12lff-flexbay`), or the name you saved it under. The last part alone works when only one profile has it (`12lff-flexbay`).

## The format

The profiles in the image come in two layers, so what every server of a model shares is written once:

```
profiles/dell/r730xd/base.conf             every R730xd : [server], [fans], [slots], [tested]
profiles/dell/r730xd/12lff-flexbay.conf    one build of it : "base = r730xd", then [bays], [zones],
                                           [zone fans], [groups], [settings], [tested]
```

`base = r730xd` in a layout's `[server]` reads `profiles/dell/r730xd/base.conf` first; what the layout says after that wins. A saved profile is one file with every section and no `base`.

**base.conf**, what the model shares:

```ini
[server]
vendor = Dell Inc.
model  = PowerEdge R730xd          # as the iDRAC and /sys/class/dmi/id/product_name name it
idrac  = 8
cpus   = 2
fans   = 6                         # "ipmitool sdr type fan" lines ending in RPM

[fans]                             # where each fan sits, facing the front
fan 1 = left wall, in front of the rear flex bay and riser 3
fan 2 = left of CPU 1, under the air shroud's duct 1

[slots]                            # the CPU port behind each slot (fan-setup show slots)
slot 3 = 0000:80:03.0              # riser 1, CPU 2
slot 6 = 0000:00:02.2 0000:00:02.3 # riser 3, CPU 1 : a card split in two shows two ports

[tested]
by    = your GitHub name, or nothing
notes = what you checked, and on what firmware
```

**A layout** (`12lff-flexbay.conf`), one build of that model:

```ini
[server]
base   = r730xd
layout = 12 x 3.5" front, 2 x 2.5" rear flex bay

[bays]                             # numbered as the SAS controller reports them
front = 0-11                       # notes : how the numbers lie on the front
rear  = 12 13

[zones]                            # a place in the server : bays, slots, CPUs
rear-left    = bays 12 13, slot 6
right-middle = slot 4, cpu 2
front-left   = bays 0 1 2

[zone fans]                        # the fans of each zone, and an optional bias
rear-left    = fans 1 2 : bias 10
right-middle = fans 4 5
front-left   = fans 1 2

[groups]                           # use, start °C, critical °C
hdd  = yes 40 55
nvme = yes 50 70

[settings]                         # container settings, all optional
FAN_SPEED                                             = 30
HIGH_FAN_SPEED                                        = 75
CPU_TEMPERATURE_THRESHOLD_TO_START_LINE_INTERPOLATION = 45
CPU_TEMPERATURE_THRESHOLD                             = 70
FAN_SPEED_BIAS                                        = 0

[tested]
by    = your GitHub name, or nothing
notes = what the fan map showed, and how long it ran
```

Rules:

- A `#` starts a note. Notes on `[slots]`, `[bays]`, `[zones]`, `[zone fans]` and `[groups]` lines are copied into the settings files with them.
- `[server]` holds `vendor`, `model`, `idrac`, `cpus`, `fans`, `layout` and `base`. A profile is offered on first run to servers with the same `model` and `fans`.
- `[fans]` lines are `fan <N> = <where it sits>`. `[slots]` lines are `slot <name> = <ports>`, each port like `0000:80:03.0`. `[bays]` lines are `<area> = <numbers or ranges>`.
- A zone's places are bays (`bays 12 13` or `bays 0-2`), slots by name (`slot 6`, named in `[slots]`), CPUs by number (`cpu 2`), and, only when nothing else fits, a device by name. Device names are the saving server's own, so prefer places in a shared profile.
- Every zone in `[zones]` needs a line in `[zone fans]`: `fans <numbers>` (`1 2`, `1-2` or `1,2`), and optionally `: bias <0 to 30>`.
- Groups are `<name> = <yes or no> <start> <critical>`, start below critical, both whole °C, and optionally `: model <pattern>` so new devices of that model join the group. `hdd`, `nvme`, `gpu` and `other` always exist.
- `[settings]` may only hold the seven settings above. They follow the same rules as in the README: speeds 0 to 100, `FAN_SPEED_BIAS` 0 to 30, `FAN_SPEED_BIAS_SIDE` left or right, `FAN_SPEED_BIAS_SPLIT` 1 to 100, and the CPU start below `CPU_TEMPERATURE_THRESHOLD`.
- `[tested]` is free text, shown when the profile loads.

## Starting from nothing

No profile for your server yet? `fan-setup` says so on its first run, and `fan-setup check` lists what the container sees. Build one in this order. Each step is a few minutes except the map.

### 1. Find fan 1, and the order of the fans

The controller only knows fan numbers. Find out where they sit:

```bash
docker exec <container> fan-test on fan 1 +40 for 3
```

Fan 1 spins up for 3 minutes. Watch its RPM in the iDRAC (Hardware, Fans), or open the lid and look, listen or feel. Note which side it's on, facing the front. Most Dell rack servers number fans 1 to 6 from left to right, and print the numbers on the fan cage. Write each fan's place in `[fans]`.

### 2. Find how the bays are numbered

```bash
docker exec <container> fan-setup show devices
```

The PLACE column shows each drive's bay as its SAS controller numbers it. To see where a number sits on the front, blink a few drives from the iDRAC (Storage, Physical Disks, select the drives, Blink), **including one in the middle**: the corner bays alone fit both "across the rows" and "down the columns". On the R730xd's 12-bay front, the numbers count down the columns. Write it in `[bays]`.

### 3. Find which slot each card is in

```bash
docker exec <container> fan-setup show slots
```

lists every card with the CPU port it hangs off. Match the cards to the risers (the diagram inside the lid, and the labels on the risers), then name each slot: `fan-setup slot 4 i915`. The container can't read slot names on its own (that needs `dmidecode`, and the BIOS slot table is wrong on some servers). On the host, [`tools/map-server.sh`](tools/map-server.sh) prints the BIOS's own slot table for comparison. A card with no temperature sensor still needs air: note which fans sit in front of it, and keep `FAN_SPEED` high enough for it.

### 4. Map which fans cool what

```bash
docker exec -d <container> fan-test map
```

It holds every fan at 30%, raises each fan alone, then neighbouring pairs, threes and fours, for 8 minutes each with a rest in between, about 4 hours on a 6-fan server. Every 30 seconds it logs every temperature to `/config/fan-map/fan-map-<date>.csv`, and at the end writes `fan-map-<date>.txt`: how far each reading moved in each step, and for each device the fewest fans that did most of its cooling. Those are the fans of the zone that device's place belongs to.

- Keep the drives spun up during the map (on Unraid: Spin Up, and set the spin-down delay to Never until it ends). A cold drive gives no numbers.
- It stops on its own if anything reaches half way from its start to its critical temperature, and always leaves the fans back to normal. `fan-test off` stops it early.
- `fan-test map plan` shows the steps and the time without starting. `step 15` makes each step longer, for slow-changing hard drives.

For one quick question instead (does fan 4 cool the GPU?), a single test runs on top of the controller and ends on its own: `fan-test on fan 4 +40 for 15`, and watch the part.

### 5. Make the zones, then save the profile

```bash
docker exec <container> fan-setup zone rear-left add bays 12 13 slot 6
docker exec <container> fan-setup zone rear-left fans 1 2
docker exec <container> fan-setup show zones
docker exec <container> fan-setup save-profile <name>
```

Fill in what the saved file leaves empty (`layout`, `[fans]` and `[tested]`), and load it back to check it: `fan-setup load-profile <name>`.

## Let an AI assistant write your profile

```bash
docker exec <container> fan-setup ai-prompt
```

prints one block to copy into ChatGPT, Claude or any other assistant: the prompt, and everything the container knows about your server, already filled in. That's the model, the fans and temperature sensors the iDRAC reports, every drive, NVMe and GPU with its bay, port, limits and temperature, your `server.conf`, `groups.conf` and `fans.conf` so far, and your latest fan map report. Serial numbers are left out. The assistant asks you a few questions, tells you what it knows of your chassis and what to check, then writes the profile.

The prompt on its own is [`profiles/AI-PROMPT.md`](profiles/AI-PROMPT.md), if you'd rather paste the outputs yourself. Under "My server:", paste `ipmitool fru` (serial lines removed), `ipmitool sdr type fan`, `ipmitool sdr type temperature`, `fan-setup list`, `fan-setup show`, and the fan map report if you ran one.

Save the result as `<your appdata folder>/profiles/<name>.conf` and load it with `docker exec <container> fan-setup load-profile <name>`. If it's wrong, the load tells you what and changes nothing.

## Share yours

If a profile works well for you, share it: open an issue or a pull request adding it under `profiles/<vendor>/<model>/`, split into the model's `base.conf` (if there isn't one yet) and a layout file, with what you tested in `[tested]`. A profile that loads cleanly may be added as it is, credited to you. It's tested only by you, so say what you checked. See [Scope and support](README.md#scope-and-support).
