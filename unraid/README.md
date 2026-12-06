# Unraid template

`dell-idrac-fan-controller-extra-devices.xml` sets up the extra-devices image with everything [GETTING-STARTED.md](../GETTING-STARTED.md) uses: the curve, the Unraid drive readings, the settings folder, the time zone and, under Show more settings, the status page and the fan bias. It starts in monitoring-only mode, so nothing changes until you've read the log.

To use it, copy it to the flash drive and pick it in Docker, Add Container, Template:

```bash
wget -O /boot/config/plugins/dockerMan/templates-user/my-dell_idrac_fan_controller.xml \
  https://raw.githubusercontent.com/baddwon/Dell_iDRAC_fan_controller_Docker/extra-devices/unraid/dell-idrac-fan-controller-extra-devices.xml
```

Then fill in the iDRAC address, user and password, and Apply. Follow [GETTING-STARTED.md](../GETTING-STARTED.md) from step 1's "You should see".

- Already running the stock controller from Community Applications? Stop it first: two controllers on one iDRAC fight over the fans.
- The container must run on the server it cools. Extra devices switch themselves off otherwise, and the log says why.
- `IDRAC_HOST=local` needs the IPMI device: add a Device, `/dev/ipmi0`.
