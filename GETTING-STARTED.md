# Getting started with extra devices and fan zones

This walks you from nothing to a server whose fans follow its drives, NVMe and GPU as well as its CPUs, with each hot spot cooled by the fans in front of it. Do the steps in order. Each one says what you should see before you go on. [EXTRA-DEVICES.md](EXTRA-DEVICES.md) has the details of every setting the fork adds, tiger's part of the [README](README.md#tiger-readme) covers the controller itself, and [DECISIONS.md](DECISIONS.md) says why things work the way they do.

Left and right always mean as you face the **front** of the server, with air flowing front to rear.

## What you need

- A Dell PowerEdge with an iDRAC the stock controller already supports (see [Requirements](README.md#requirements)). Fan zones, the fan bias and fan tests also need an iDRAC that accepts single-fan commands. Step 5 checks that.
- Docker on the server itself. Extra devices only work when the container runs on the server it cools, because they read that machine's `/sys`.
- For hard drive and SAS drive temperatures: **Unraid**. Docker hides those temperatures from containers, and Unraid keeps its own readings in a file the container can read. NVMe drives and GPUs work on any host.
- A folder for the container's settings (appdata on Unraid).

## 1. Start the container, watching only

Start with `MONITORING_ONLY_MODE=true`. The controller then reads and logs everything but leaves the fans to Dell, so nothing can go wrong while you set up.

On Unraid, use the template in [`unraid/`](unraid/dell-idrac-fan-controller-extra-devices.xml) (see [its notes](unraid/README.md)). Anywhere else, use the command below. Replace the iDRAC address, user and password, and the appdata path.

```bash
docker run -d \
  --name dell_idrac_fan_controller \
  --restart unless-stopped \
  -e IDRAC_HOST=<iDRAC IP address> \
  -e IDRAC_USERNAME=<iDRAC user> \
  -e IDRAC_PASSWORD=<iDRAC password> \
  -e FAN_SPEED=30 \
  -e HIGH_FAN_SPEED=75 \
  -e CPU_TEMPERATURE_THRESHOLD_TO_START_LINE_INTERPOLATION=45 \
  -e CPU_TEMPERATURE_THRESHOLD=70 \
  -e CHECK_INTERVAL=30 \
  -e TZ=<your time zone, e.g. America/Chicago> \
  -e EXTRA_DEVICES=true \
  -e MONITORING_ONLY_MODE=true \
  -e STATUS_PAGE=/status/fan.html \
  -v <appdata>/dell_idrac_fan_controller:/config \
  -v <appdata>/dell_idrac_fan_controller/status:/status \
  -v /var/local/emhttp:/unraid/emhttp:ro \
  -v /usr/share/zoneinfo:/usr/share/zoneinfo:ro \
  ghcr.io/baddwon/dell_idrac_fan_controller:extra-devices
```

What each part is for:

| Part | Why |
| --- | --- |
| `FAN_SPEED`, `HIGH_FAN_SPEED` and the two CPU temperatures | The fan curve: `FAN_SPEED` while everything is cool, rising to `HIGH_FAN_SPEED` as the CPUs go from 45 to 70 °C, Dell's own profile above 70. Devices and zones ride on this same curve. Keep `HIGH_FAN_SPEED` set: without it there is no curve, and zones can't work |
| `EXTRA_DEVICES=true` | Turns on everything in this guide. `false` (the default) is the stock controller, unchanged |
| `/config` | Where the settings files (`server.conf`, `groups.conf`, `fans.conf`, `devices.list`), saved profiles and fan map results live |
| `/var/local/emhttp` (read-only) | Unraid's drive readings. Leave it out on other hosts |
| `/usr/share/zoneinfo` (read-only) | So the log shows your local time. The image has no time zone data of its own |
| `STATUS_PAGE` and `/status` | Optional: a web page rewritten every check. See [Status page](EXTRA-DEVICES.md#status-page) |

**You should see**, in `docker logs dell_idrac_fan_controller`:

```
Extra devices: first start, discovering devices into /config
  added   serial:... (disk1, hdd)
  ...
Extra devices: Enabled (/config)
  none enabled yet : run "fan-setup" in the container, or edit /config/groups.conf
```

If it says `Disabled, this container could not be shown to run on the server it cools`, the container is not on the server whose iDRAC you gave it. Extra devices only work there.

## 2. Check what it found

```bash
docker exec dell_idrac_fan_controller fan-setup list
```

**You should see** one line per drive, NVMe and GPU, with its temperature now, the limit it publishes (if any), the **bay** for drives behind a SAS controller, and the **port** (the CPU's PCIe root port) for cards:

```
  ID                     TYPE  NAME      MODEL                  NOW PUBLISHED BAY PORT
  serial:TESTSAS1        hdd   flex1   ST600MM0006           41°C      60°C  13 -
  pci:0000:84:00.0       gpu   i915      i915                  55°C             - 0000:80:02.0
```

- A drive missing from the list: on Unraid, check the `/var/local/emhttp` mapping. Elsewhere, hard drives can't be read.
- `spun down` is fine. A spun-down drive counts as cool.
- No bays (all `-`): your controller doesn't report them. Zones can still name drives one by one.

## 3. Turn on the groups

```bash
docker exec -it dell_idrac_fan_controller fan-setup
```

First, if a profile was made on your model with the same number of fans, it offers to load it: answer y to take its slots, zones, fans and group limits, and steps 6 and 7 are done for you. If none fits, it says so and lists the two ways to build one (with an AI assistant through `fan-setup ai-prompt`, or by hand, see [PROFILE-GUIDE.md](PROFILE-GUIDE.md#starting-from-nothing)). Carry on either way: without a profile every device drives every fan, which is safe.

Then it asks y/n for each group (hard drives, NVMe, GPUs, other cards) with proposed **start** and **critical** temperatures. Start is where that group begins raising the fans, critical is where the fans go to Dell's own profile. The proposals come from the lowest limit the devices publish. Answer n to open `groups.conf` in `nano` and set your own, or set them later with `fan-setup group hdd yes 40 55`.

Sensible starting points, the ones the R730xd profile uses:

| Group | Start | Critical | Why |
| --- | --- | --- | --- |
| Hard drives | 40 | 55 | Drives last longest under about 45 °C. 55 is a common rated limit |
| NVMe | 50 | 70 | Most NVMe drives warn at 70 and throttle soon after |
| GPU | 70 | 90 | GPUs run warm and have their own fans |

**You should see** each enabled device listed at the next start, and on the next check (no restart needed) the log's group columns show the hottest device of each group.

Check the whole setup at any point. Each line says OK, or what to fix:

```bash
docker exec dell_idrac_fan_controller fan-setup check
```

And see everything as tables (groups, devices with their place and zone, zones, fans, slots):

```bash
docker exec dell_idrac_fan_controller fan-setup show
```

Your own groups work too, for example the array drives apart from the flex bay: `fan-setup group array yes 38 50`, then `fan-setup move bays 0-11 to array`.

## 4. Watch it for a while

Leave it in monitoring-only mode for a few hours. Read the log or the status page. The Comment column says when a device starts driving the fans: `flex1 46°C is the hottest relative to its limits, it drives the fan curve.` In monitoring-only mode that's what it *would* do.

When the numbers make sense, recreate the container without `MONITORING_ONLY_MODE` (or with `false`). The controller now sets the fans. Stopping the container always hands the fans back to Dell.

## 5. Check that single fans can be set

Zones, the bias and fan tests set fans one at a time. Check that your iDRAC allows it (this takes 2 minutes and needs the controller out of monitoring-only mode):

```bash
docker exec dell_idrac_fan_controller fan-setup check fans
```

It raises fan 1 by 20 points through the running controller, compares every fan's RPM before and after, turns the test off and tells you whether fan 1 rose on its own. To watch it yourself instead:

```bash
docker exec dell_idrac_fan_controller fan-test on fan 1 +20 for 5
```

**You should see** fan 1's RPM rise in the iDRAC (Hardware, Fans) while the others stay put, and the log say `Test on, 5 min left: fan 1 +20.` It ends on its own after 5 minutes (`fan-test off` ends it now).

If the log says `Fan 1 could not be set on its own`, your iDRAC refuses single-fan commands. Everything else still works, but skip zones and the bias.

## 6. Find which fans cool what

Either load a profile for your server, if one exists:

```bash
docker exec dell_idrac_fan_controller fan-setup profiles
docker exec dell_idrac_fan_controller fan-setup load-profile <name>
```

or map your own server. The map runs on its own for about 4 hours on a 6-fan server, raising fans one by one, then in pairs, threes and fours, and logging every temperature:

```bash
docker exec dell_idrac_fan_controller fan-test map plan    # what it will do, without starting
docker exec -d dell_idrac_fan_controller fan-test map      # start it in the background
```

For useful numbers, keep the drives spun up during the map (on Unraid: Spin Up in the Main tab, and set the spin-down delay to Never until it ends). A spun-down drive doesn't warm up, so the map can't tell which fans cool it. The map stops on its own if anything gets half way to its critical temperature, and always leaves the fans back to normal.

**You should see** `/config/fan-map/fan-map-<date>.txt`: for each device, the fewest fans that gave it most of its cooling. Those are the fans of the zone that device's place belongs to.

To learn which bay number sits where on the front, blink a few drives from the iDRAC (Storage, Physical Disks, select, Blink), including one in the middle of the cage. The corner bays alone fit more than one numbering.

## 7. Write the zones

A zone is a place (bays, a slot, a CPU) and the fans in front of it. First name the slots your cards are in, since the container can't read slot names itself:

```bash
docker exec dell_idrac_fan_controller fan-setup show slots     # every card's port, and the slots named so far
docker exec dell_idrac_fan_controller fan-setup slot 6 cache cache2   # the slot these cards are in (the riser label)
```

Then one zone per place the map found:

```bash
docker exec dell_idrac_fan_controller fan-setup zone rear-left add bays 12 13 slot 6
docker exec dell_idrac_fan_controller fan-setup zone rear-left fans 1 2
docker exec dell_idrac_fan_controller fan-setup zone rear-left bias 10     # optional: extra points at low speed
```

That writes `server.conf` (the places) and `fans.conf` (the fans), which you can also edit by hand. The container picks them up on its next check. Leave out what the map couldn't place: anything in no zone drives every fan, as before. See [Fan zones](EXTRA-DEVICES.md#fan-zones) for the rules.

**You should see**, with `fan-setup show zones`, what landed in each zone, and at the next start:

```
Fan zones: Enabled
  rear-left: fans 1 2, bias +10: flex1 (bay 13), flex2 (bay 12), cache2 (slot 6), cache (slot 6)
```

and in the log, `41/41/30/30/30/30` in the Fans % column and comments like `flex1 41°C drives rear-left (fans 1 2).` Anything a zone names that the server doesn't have is listed as `Ignored:` instead.

## 8. Save it, and share it

```bash
docker exec dell_idrac_fan_controller fan-setup save-profile <name, e.g. r730xd-12lff-flexbay>
```

It is written to `/config/profiles/<name>.conf`. Fill in what it leaves empty: the layout, where each fan sits, and what you tested. [PROFILE-GUIDE.md](PROFILE-GUIDE.md) explains the format and has a prompt you can give an AI assistant to write or check one. If it works well, share it as a pull request to `profiles/<vendor>/<model>/`, split into the model's `base.conf` (fans and slots) and a layout file, like the R730xd one.

## If something goes wrong

- **Back to Dell's fans:** stop the container. It hands the fans back to Dell on the way out.
- **Undo zones:** `fan-setup zone <name> delete`, or delete the lines from `server.conf` and `fans.conf`. No restart needed.
- **Undo everything this guide added:** set `EXTRA_DEVICES=false` and recreate the container. It is then the stock controller.
- **A test or map still running:** `docker exec dell_idrac_fan_controller fan-test off`.
- **Something looks wrong in the log:** `fan-setup check` says what is set up wrong, `fan-setup show` shows the whole setup, `fan-setup list` what the container reads right now, and the startup lines say what is enabled and why.
