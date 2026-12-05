# Fork decisions and changes

This fork (`baddwon/Dell_iDRAC_fan_controller_Docker`, branch `extra-devices`) adds one thing to tigerblue77's controller: **temperatures from drives, NVMe and GPUs can drive the same fan curve as the CPUs**. It also adds a per-fan bias, server profiles and a status page on top of that. This file records every design decision, the reason for it, and what each change touched, so anyone (including upstream) can follow why the code looks the way it does.

Everything here is off unless `EXTRA_DEVICES=true`. With it off, the container behaves exactly like upstream.

## Principles

| Principle | What it means in practice |
| --- | --- |
| **Integration, not improvement** | Hook into tiger's code at as few points as possible. Our code lives in our own files (`extra_devices.sh`, `fan-setup.sh`). Tiger's files only get one-line hooks. Never refactor, restyle or "fix" upstream code. |
| **Kill switch** | `EXTRA_DEVICES=false` (the default) must equal upstream behaviour exactly. Every new setting is ignored without it. Tests prove it. |
| **No new dependencies** | Use only the packages tiger's image already has. The one exception is `nano`, so `fan-setup` can open `devices.conf`. No new host requirements either: no kernel modules, no extra runtimes. |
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

- **Problem:** at tiger's 50% base, frigate at 39 °C was already well cooled, which was louder than needed.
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
  - Fans 1 and 2 at 70% for 10 minutes: frigate 46 → 43 °C and frigate2 42 → 39 °C.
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
- **Seen live (2026-12-05):** the left side runs cooler, frigate 39 → 38 °C. The right side runs warmer: CPU 2 37 → 41 °C and the GPU 49 → 55 °C. Both stay below their start points.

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

In total, tiger's two scripts carry a few dozen added lines, all of them hooks that do nothing with `EXTRA_DEVICES` off. Everything else is in our own files.

## Parked

- **Per-group fans:** for example, the GPU group drives only fans 4 to 6. This is the real "fans in front of the hot part". It needs a design pass first.
- **NVIDIA and `drivetemp`:** see above.
- **Offering this upstream:** open an issue on tiger's repo first to ask whether it's wanted.
