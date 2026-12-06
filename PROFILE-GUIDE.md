# Fan profile guide

A **fan profile** is one small text file that holds a tested fan setup for one kind of server: the curve, the temperature limits for drives, NVMe and GPUs, the fan zones (which fans cool which place), and the fan speed bias. You can save yours, load someone else's, or have an AI assistant write one for you.

Profiles only work with `EXTRA_DEVICES=true`. They never hold serial numbers, passwords or addresses, so they are safe to share.

## Orientation

**Left and right are as you face the front of the server**, with air flowing from the front to the rear.

The controller only knows fan numbers. Zones name fans by number, and `FAN_SPEED_BIAS_SIDE=left` means "the fan 1 end", so every profile records which physical side fan 1 is on (`fan 1 side`). On most Dell rack servers fan 1 is on the left, but check yours (see [Starting from nothing](#starting-from-nothing)).

## Commands

| Command | What it does |
| --- | --- |
| `docker exec <container> fan-setup --profiles` | List the profiles you saved and the ones that come with the image |
| `docker exec <container> fan-setup --save-profile <name>` | Save your current setup to `/config/profiles/<name>.conf`. Then fill in its `[server]` lines |
| `docker exec <container> fan-setup --load-profile <name or file>` | Write the profile's group limits and zones to `devices.conf`, and print the settings to put in your container template |
| `docker exec <container> fan-test on fan <N> <+X or X> for <minutes>` | Nudge or hold single fans for a while, to find which fans cool what |
| `docker exec -d <container> fan-test map` | Test every fan and neighbouring set of fans on its own, and report which fans cool which device |
| `docker exec <container> fan-setup --check` | Check what the container sees: the fans, CPUs, devices and bays, Unraid's readings, your zones, and a matching profile. `--check fans` also proves single fans can be set |
| `docker exec <container> fan-setup --ai-prompt` | Print a prompt for an AI assistant with your server's details filled in |

A loaded profile's group limits take effect on the next check. Its `[settings]` are container settings, so put them in your template (or `docker run -e ...`) and recreate the container: a profile can't change them from inside the container. A profile is checked before anything is written, and a bad one changes nothing.

## The format

```ini
# Fan profile : Dell PowerEdge R730xd, 12 x 3.5" front bays plus the rear 2 x 2.5" flex bay.

[server]
model      = PowerEdge R730xd          # as "ipmitool fru" or the iDRAC names it
layout     = 12 x 3.5" front, 2 x 2.5" rear flex bay, 2 CPUs, Intel Arc GPU in a riser
fans       = 6                         # "ipmitool sdr type fan" lines ending in RPM
fan 1 side = left                      # facing the front
fan 1      = rear flex bay, and the NVMe carrier above it   # optional : what each fan cools, one line per fan
fan 2      = rear flex bay and CPU 1
bays       = front bays count down the columns : 0 to 2 on the left, top to bottom, then 3 to 5, 6 to 8, 9 to 11 ; 12 and 13 are the rear flex bay
notes      = What you tested and what you saw.

[settings]                             # container settings, all optional
FAN_SPEED                                             = 30
HIGH_FAN_SPEED                                        = 75
CPU_TEMPERATURE_THRESHOLD_TO_START_LINE_INTERPOLATION = 45
CPU_TEMPERATURE_THRESHOLD                             = 70
FAN_SPEED_BIAS                                        = 0

[group hdd]                            # also: nvme, gpu, other
enabled  = yes
start    = 40                          # °C where this group starts raising the fans
critical = 55                          # °C where the fans go to Dell's own profile

[zone rear-left]                       # a place in the server and the fans that cool it
fans     = 1 2                         # the fans, as the iDRAC numbers them
bays     = 12 13                       # drives, by bay number (fan-setup --list shows them)
devices  = cache cache2                # anything else, by name : your names, not mine
cpus     =                             # CPUs, by number
bias     = 10                          # optional : extra points at low speed, instead of FAN_SPEED_BIAS
```

Rules:

- `[server]` is for people: any `key = value` line is fine there and is shown when the profile loads. `fan N` lines (what each fan cools, as far as you know) and `bays` (how the bay numbers lie on the front) make a profile far more useful to the next person with the same server. Check the bay order by blinking a few disks from the iDRAC (Storage, Physical Disks, Blink), including one in the middle: the corner bays alone fit both row and column order.
- Sections are `[server]`, `[settings]`, `[group hdd]`, `[group nvme]`, `[group gpu]`, `[group other]` and any number of `[zone <name>]`. A `#` starts a comment.
- `[settings]` may only hold the seven settings above. They follow the same rules as in the README: speeds 0 to 100, `FAN_SPEED_BIAS` 0 to 30, `FAN_SPEED_BIAS_SIDE` left or right, `FAN_SPEED_BIAS_SPLIT` 1 to 100, and the CPU start below `CPU_TEMPERATURE_THRESHOLD`.
- In a group, `enabled` is yes or no, and `start` must be below `critical`, both whole °C.
- Single devices stay in your `devices.conf`. A profile only sets groups and zones.
- A zone needs `fans`, and holds any of `bays`, `devices`, `cpus` (numbers or ranges like `1-2`) and `bias` (0 to 30). Loading a profile with zones replaces the zones in `devices.conf`; one without zones leaves them alone. Bays and CPUs carry over to any server with the same layout; device names are the saving server's own, so check them against `fan-setup --list` after loading. See [Fan zones](README.md#fan-zones) for how they move the fans.

## Starting from nothing

No profile for your server yet? `fan-setup` says so on its first run, and `fan-setup --check` lists what the container sees. Build one in this order. Each step is a few minutes except the map.

### 1. Find fan 1, and the order of the fans

The controller only knows fan numbers. Find out where they sit:

```bash
docker exec <container> fan-test on fan 1 +40 for 3
```

Fan 1 spins up for 3 minutes. Watch its RPM in the iDRAC (Hardware, Fans), or open the lid and look, listen or feel. Note which side it's on, facing the front. Most Dell rack servers number fans 1 to 6 from left to right, and print the numbers on the fan cage. Write it in the profile as `fan 1 side = left`.

### 2. Find how the bays are numbered

```bash
docker exec <container> fan-setup --list
```

The BAY column is each drive's bay as its SAS controller numbers it. To see where a number sits on the front, blink a few drives from the iDRAC (Storage, Physical Disks, select the drives, Blink), **including one in the middle**: the corner bays alone fit both "across the rows" and "down the columns". On the R730xd's 12-bay front, the numbers count down the columns. Write it in the profile as a `bays` line.

### 3. Find where the cards sit

GPUs, NVMe carriers and network cards sit in risers, behind particular fans. The diagram on the inside of the lid shows the risers and slots. On the host, [`tools/map-server.sh`](tools/map-server.sh) lists every PCIe slot with the card in it (the container can't read slot numbers). A card with no temperature sensor still needs air: note which fans sit in front of it, and keep `FAN_SPEED` high enough for it.

### 4. Map which fans cool what

```bash
docker exec -d <container> fan-test map
```

It holds every fan at 30%, raises each fan alone, then neighbouring pairs, threes and fours, for 8 minutes each with a rest in between, about 4 hours on a 6-fan server. Every 30 seconds it logs every temperature to `/config/fan-map/fan-map-<date>.csv`, and at the end writes `fan-map-<date>.txt`: how far each reading moved in each step, and for each device the fewest fans that did most of its cooling. Those are your zones.

- Keep the drives spun up during the map (on Unraid: Spin Up, and set the spin-down delay to Never until it ends). A cold drive gives no numbers.
- It stops on its own if anything reaches half way from its start to its critical temperature, and always leaves the fans back to normal. `fan-test off` stops it early.
- `fan-test map plan` shows the steps and the time without starting. `step 15` makes each step longer, for slow-changing hard drives.

For one quick question instead (does fan 4 cool the GPU?), a single test runs on top of the controller and ends on its own: `fan-test on fan 4 +40 for 15`, and watch the part.

### 5. Write the profile

Either let an AI assistant write it from everything above (next section), or save your setup and fill it in by hand:

```bash
docker exec <container> fan-setup --save-profile <name>
```

Add a `[zone]` for each place the map found (see [The format](#the-format)), fill in the `[server]` lines, and load it back to check it: `fan-setup --load-profile <name>`.

## Let an AI assistant write your profile

```bash
docker exec <container> fan-setup --ai-prompt
```

prints one block to copy into ChatGPT, Claude or any other assistant: the prompt, and everything the container knows about your server, already filled in. That's the model, the fans and temperature sensors the iDRAC reports, every drive, NVMe and GPU with its bay, limits and temperature, your zones so far, and your latest fan map report. Serial numbers are left out. The assistant asks you a few questions, tells you what it knows of your chassis and what to check, then writes the profile.

The prompt on its own is [`profiles/AI-PROMPT.md`](profiles/AI-PROMPT.md), if you'd rather paste the outputs yourself. Under "My server:", paste `ipmitool fru` (serial lines removed), `ipmitool sdr type fan`, `ipmitool sdr type temperature`, `fan-setup --list`, and the fan map report if you ran one.

Save the result as `<your appdata folder>/profiles/<name>.conf` (for example `dell-r730xd-12lff-flexbay.conf`) and load it with `docker exec <container> fan-setup --load-profile <name>`. If it's wrong, the load tells you what and changes nothing.

## Share yours

If a profile works well for you, share it: open an issue or a pull request adding it to the `profiles/` folder, with what you tested in its `notes`. Profiles that work for several people ship with the next release.
