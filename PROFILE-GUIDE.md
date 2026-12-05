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

A loaded profile's group limits take effect on the next check. Its `[settings]` are container settings, so put them in your template (or `docker run -e ...`) and recreate the container: a profile can't change them from inside the container. A profile is checked before anything is written, and a bad one changes nothing.

## The format

```ini
# Fan profile : Dell PowerEdge R730xd, 12 x 3.5" front bays plus the rear 2 x 2.5" flex bay.

[server]
model      = PowerEdge R730xd          # as "ipmitool fru" or the iDRAC names it
layout     = 12 x 3.5" front, 2 x 2.5" rear flex bay, 2 CPUs, Intel Arc GPU in a riser
fans       = 6                         # "ipmitool sdr type fan" lines ending in RPM
fan 1 side = left                      # facing the front
notes      = What you tested and what you saw.

[settings]                             # container settings, all optional
FAN_SPEED                                             = 30
HIGH_FAN_SPEED                                        = 75
CPU_TEMPERATURE_THRESHOLD_TO_START_LINE_INTERPOLATION = 45
CPU_TEMPERATURE_THRESHOLD                             = 70
FAN_SPEED_BIAS                                        = 20
FAN_SPEED_BIAS_SIDE                                   = left
FAN_SPEED_BIAS_SPLIT                                  = 50

[group hdd]                            # also: nvme, gpu, other
enabled  = yes
start    = 40                          # °C where this group starts raising the fans
critical = 55                          # °C where the fans go to Dell's own profile
```

Rules:

- Sections are `[server]`, `[settings]` and `[group hdd]`, `[group nvme]`, `[group gpu]`, `[group other]`. A `#` starts a comment.
- `[settings]` may only hold the seven settings above. They follow the same rules as in the README: speeds 0 to 100, `FAN_SPEED_BIAS` 0 to 30, `FAN_SPEED_BIAS_SIDE` left or right, `FAN_SPEED_BIAS_SPLIT` 1 to 100, and the CPU start below `CPU_TEMPERATURE_THRESHOLD`.
- In a group, `enabled` is yes or no, and `start` must be below `critical`, both whole °C.
- Single devices stay in your `devices.conf`. A profile only sets groups.

## Find which fans cool what

Before you set a bias, find out which fans actually cool your hot spot. This is how the R730xd profile was made:

1. Stop the controller and note the temperature of the hot part (in Unraid, the iDRAC, or `docker exec <container> fan-setup --list`).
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

Copy everything from **"Prompt"** below into ChatGPT, Claude or any other assistant, then paste the four command outputs where it says so.

The commands, run on the server (or with `-I lanplus -H <idrac> -U <user> -P <password>` from elsewhere):

```bash
ipmitool fru                          # 1. what the server is (remove serial numbers if you like)
ipmitool sdr type fan                 # 2. the fans
ipmitool sdr type temperature         # 3. CPU, inlet and exhaust temperatures
docker exec <container> fan-setup --list   # 4. the drives, NVMe and GPUs this container sees
```

### Prompt

> You are helping me write a fan profile for the Dell iDRAC fan controller (Docker image with `EXTRA_DEVICES=true`). A profile is an INI-style text file with these sections, and nothing else:
>
> - `[server]` with `model`, `layout`, `fans`, `fan 1 side` (left or right, facing the front of the server, air flowing front to rear) and `notes`.
> - `[settings]` with only these keys, each optional: `FAN_SPEED` (0 to 100, the speed when everything is cool), `HIGH_FAN_SPEED` (0 to 100, above `FAN_SPEED`, the speed at the top of the curve), `CPU_TEMPERATURE_THRESHOLD_TO_START_LINE_INTERPOLATION` (°C where the curve starts rising), `CPU_TEMPERATURE_THRESHOLD` (°C where the fans go to Dell's own profile, above the start), `FAN_SPEED_BIAS` (0 to 30 percentage points extra on the edge fan of one side, faded out by half way up the curve), `FAN_SPEED_BIAS_SIDE` (left = the fan 1 end, or right), `FAN_SPEED_BIAS_SPLIT` (1 to 100, the share of fans that get a bias).
> - `[group hdd]`, `[group nvme]`, `[group gpu]`, `[group other]`, each with `enabled` (yes or no), `start` and `critical` (whole °C, start below critical). A device group raises the fans from its `start` the way the CPUs do from theirs, and sends the fans to Dell's profile at `critical`.
>
> Rules: never include serial numbers, IP addresses, user names or passwords. Keep `critical` at or below the limit the device publishes (the PUBLISHED column of `fan-setup --list`), and at or below 55 °C for spinning hard drives unless their datasheet says otherwise. Keep `FAN_SPEED` at 20 or more unless I ask for less. Only suggest a bias if I tell you which fans cool my hot spot; otherwise leave `FAN_SPEED_BIAS` out and tell me how to find out (two fans fast, the rest slow, for 10 minutes, then the other end). Explain each number you chose in one short line, and ask me before guessing anything you can't see in my outputs.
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
