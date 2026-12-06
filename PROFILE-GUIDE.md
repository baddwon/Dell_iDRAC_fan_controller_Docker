# Fan profile guide

A **fan profile** is one small text file that holds a tested fan setup for one kind of server: the curve, the fan speed bias, and the temperature limits for drives, NVMe and GPUs. You can save yours, load someone else's, or have an AI assistant write one for you.

Profiles only work with `EXTRA_DEVICES=true`. They never hold serial numbers, passwords or addresses, so they are safe to share.

## Orientation

**Left and right are as you face the front of the server**, with air flowing from the front to the rear.

The controller only knows fan numbers. `FAN_SPEED_BIAS_SIDE=left` means "the fan 1 end", so every profile records which physical side fan 1 is on (`fan 1 side`). On most Dell rack servers fan 1 is on the left, but check yours (see [Find which fans cool what](#find-which-fans-cool-what)).

## Commands

| Command | What it does |
| --- | --- |
| `docker exec <container> fan-setup --profiles` | List the profiles you saved and the ones that come with the image |
| `docker exec <container> fan-setup --save-profile <name>` | Save your current setup to `/config/profiles/<name>.conf`. Then fill in its `[server]` lines |
| `docker exec <container> fan-setup --load-profile <name or file>` | Write the profile's group limits to `devices.conf`, and print the settings to put in your container template |
| `docker exec <container> fan-test on fan <N> <+X or X> for <minutes>` | Nudge or hold single fans for a while, to find which fans cool what |
| `docker exec -d <container> fan-test map` | Test every fan and neighbouring set of fans on its own, and report which fans cool which device |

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

## Find which fans cool what

Before you write zones or set a bias, find out which fans actually cool what.

The thorough way is a fan map. Start it, leave it about 4 hours, and read the report in `/config/fan-map/`:

```bash
docker exec -d <container> fan-test map
```

It raises each fan, then each pair, three and four of neighbouring fans, logs every temperature, and lists for each device the fewest fans that do most of its cooling. Those are your zones and the `fan N` lines of your `[server]` section, and the report is the fifth output for the AI prompt below.

The quick way is a single fan test, which runs on top of the controller and ends on its own:

1. Note the temperature of the hot part (in Unraid, the iDRAC, the status page, or `docker exec <container> fan-setup --list`).
2. Raise two fans for 10 minutes: `docker exec <container> fan-test on fan 1-2 +40 for 10`
3. Watch the hot part, and the CPUs. Then try the fans in the middle and at the other end.
4. The fans that cooled it are that part's zone. Write what you saw in `notes`.

The R730xd profile was made by hand, with the controller stopped, before `fan-test` existed:

1. Stop the controller and note the temperature of the hot part.
2. Set two fans fast and the rest slow for 10 minutes. Fan N is identifier N - 1, so fans 1 and 2 are `0x00` and `0x01`, and 0x46 is 70%, 0x1e is 30%:

   ```bash
   ipmitool -I lanplus -H <idrac> -U <user> -P <password> raw 0x30 0x30 0x01 0x00            # manual control
   ipmitool -I lanplus -H <idrac> -U <user> -P <password> raw 0x30 0x30 0x02 0xff 0x1e       # every fan 30%
   ipmitool -I lanplus -H <idrac> -U <user> -P <password> raw 0x30 0x30 0x02 0x00 0x46       # fan 1 70%
   ipmitool -I lanplus -H <idrac> -U <user> -P <password> raw 0x30 0x30 0x02 0x01 0x46       # fan 2 70%
   ```

3. Watch the hot part. Then try the fans at the other end. Hand the fans back to Dell when you're done: `raw 0x30 0x30 0x01 0x01`.
4. The end that cooled it is your bias side. Write what you saw in `notes`.

Don't leave the fans slow and unattended while you test: stop if anything passes its critical temperature.

## Let an AI assistant write your profile

Copy everything from **"Prompt"** below into ChatGPT, Claude or any other assistant, then paste the command outputs where it says so (the fan map report too, if you ran one).

The commands, run on the server (or with `-I lanplus -H <idrac> -U <user> -P <password>` from elsewhere):

```bash
ipmitool fru                          # 1. what the server is (remove serial numbers if you like)
ipmitool sdr type fan                 # 2. the fans
ipmitool sdr type temperature         # 3. CPU, inlet and exhaust temperatures
docker exec <container> fan-setup --list   # 4. the drives, NVMe and GPUs this container sees
cat /config/fan-map/fan-map-*.txt          # 5. optional : a fan map report (fan-test map), inside the container
```

### Prompt

> You are helping me write a fan profile for the Dell iDRAC fan controller (Docker image with `EXTRA_DEVICES=true`). A profile is an INI-style text file with these sections, and nothing else:
>
> - `[server]` with `model`, `layout`, `fans`, `fan 1 side` (left or right, facing the front of the server, air flowing front to rear), one `fan N` line per fan saying what it sits in front of (from the chassis layout of this model, marked as a guess unless I tested it), `bays` (how the drive bay numbers lie on the front, marked as a guess unless I blinked the disks to check) and `notes`.
> - `[settings]` with only these keys, each optional: `FAN_SPEED` (0 to 100, the speed when everything is cool), `HIGH_FAN_SPEED` (0 to 100, above `FAN_SPEED`, the speed at the top of the curve), `CPU_TEMPERATURE_THRESHOLD_TO_START_LINE_INTERPOLATION` (°C where the curve starts rising), `CPU_TEMPERATURE_THRESHOLD` (°C where the fans go to Dell's own profile, above the start), `FAN_SPEED_BIAS` (0 to 30 percentage points extra on the edge fan of one side, faded out by half way up the curve), `FAN_SPEED_BIAS_SIDE` (left = the fan 1 end, or right), `FAN_SPEED_BIAS_SPLIT` (1 to 100, the share of fans that get a bias).
> - `[group hdd]`, `[group nvme]`, `[group gpu]`, `[group other]`, each with `enabled` (yes or no), `start` and `critical` (whole °C, start below critical). A device group raises the fans from its `start` the way the CPUs do from theirs, and sends the fans to Dell's profile at `critical`.
> - Any number of `[zone <name>]` sections: a place in the server and the fans in front of it. Each has `fans` (fan numbers), and any of `bays` (drive bay numbers, from the BAY column of `fan-setup --list`), `devices` (device names from the NAME column), `cpus` (CPU numbers) and `bias` (0 to 30 extra points at low speed for those fans, which replaces `FAN_SPEED_BIAS` there). The hottest member of a zone raises only the zone's fans; anything in no zone raises every fan. Only write a zone from a fan map report or a fan test I ran; a zone from the chassis layout alone goes in as a comment marked as a guess.
>
> Rules: never include serial numbers, IP addresses, user names or passwords. Keep `critical` at or below the limit the device publishes (the PUBLISHED column of `fan-setup --list`), and at or below 55 °C for spinning hard drives unless their datasheet says otherwise. Keep `FAN_SPEED` at 20 or more unless I ask for less. Prefer zones to `FAN_SPEED_BIAS`, and only suggest either if I tell you which fans cool what; otherwise leave them out and tell me to run `fan-test map`. Explain each number you chose in one short line, and ask me before guessing anything you can't see in my outputs.
>
> First ask me: what runs hot or worries me, whether I care more about noise or temperatures, and whether I know which fans cool which area. Then write the profile in one code block.
>
> My outputs:
>
> 1. `ipmitool fru`: (paste here)
> 2. `ipmitool sdr type fan`: (paste here)
> 3. `ipmitool sdr type temperature`: (paste here)
> 4. `fan-setup --list`: (paste here)

Save the result as `<your appdata folder>/profiles/<name>.conf` (for example `dell-r730xd-12lff-flexbay.conf`) and load it with `docker exec <container> fan-setup --load-profile <name>`. If it's wrong, the load tells you what and changes nothing.

## Share yours

If a profile works well for you, share it: open an issue or a pull request adding it to the `profiles/` folder, with what you tested in its `notes`. Profiles that work for several people ship with the next release.
