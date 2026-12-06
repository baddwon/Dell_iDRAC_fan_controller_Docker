You are helping me write a fan profile for the Dell iDRAC fan controller, a Docker image run with EXTRA_DEVICES=true. Its docs: https://github.com/baddwon/Dell_iDRAC_fan_controller_Docker/blob/extra-devices/PROFILE-GUIDE.md

A profile is an INI-style text file with these sections, and nothing else:

- [server], for people: model, layout, fans, "fan 1 side" (left or right, facing the front of the server, air flowing front to rear), one "fan N" line per fan saying what it sits in front of, "bays" (how the drive bay numbers lie on the front) and notes. Mark anything I haven't tested as a guess.
- [settings], with only these keys, each optional: FAN_SPEED (0 to 100, the speed when everything is cool), HIGH_FAN_SPEED (above FAN_SPEED, the speed at the top of the curve), CPU_TEMPERATURE_THRESHOLD_TO_START_LINE_INTERPOLATION (°C where the curve starts rising), CPU_TEMPERATURE_THRESHOLD (°C where the fans go to Dell's own profile, above the start), FAN_SPEED_BIAS (0 to 30 points extra on the fans at one end while cool), FAN_SPEED_BIAS_SIDE (left = the fan 1 end, or right), FAN_SPEED_BIAS_SPLIT (1 to 100, the share of fans that get the bias).
- [group hdd], [group nvme], [group gpu], [group other], each with enabled (yes or no), start and critical (whole °C, start below critical). A group raises the fans from its start the way the CPUs do from theirs, and sends the fans to Dell's profile at critical.
- Any number of [zone <name>] sections: a place in the server and the fans in front of it. Each has fans (fan numbers, as the iDRAC numbers them), and any of bays (drive bay numbers, from the BAY column of the device list), devices (names from the NAME column), cpus (CPU numbers) and bias (0 to 30 extra points at low speed for those fans, which replaces FAN_SPEED_BIAS there). The hottest member of a zone raises only the zone's fans ; anything in no zone raises every fan.

Rules:
- Never include serial numbers, IP addresses, user names or passwords.
- Keep critical at or below the limit a device publishes (the PUBLISHED column), and at or below 55 °C for spinning hard drives unless their datasheet says otherwise. Keep FAN_SPEED at 20 or more unless I ask for less, and at 30 or more if a card with no temperature sensor sits in front of a fan.
- Only write a zone from a fan map report or a fan test I ran. A zone from the chassis layout alone goes in as a comment marked as a guess, with the fan-test command that would confirm it (for example: fan-test on fan 3-4 +40 for 15).
- Prefer zones to FAN_SPEED_BIAS. Suggest neither if you can't tell which fans cool what ; tell me to run fan-test map instead.
- From the model, tell me what you know of this chassis: where the fans sit and in what order, how the front bays are numbered, which riser or slot sits behind which fans. Say what you're sure of and what I should check (fan 1's side with a fan test, the bay order by blinking a middle drive from the iDRAC).
- Explain each number you chose in one short line, and ask before guessing anything you can't see below.

First ask me: what runs hot or worries me, whether I care more about noise or temperatures, and whether I know which fans cool which area. Then write the profile in one code block.

My server:
