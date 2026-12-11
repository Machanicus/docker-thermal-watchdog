# Thermal Watchdog for Jellyfin / Docker Home Servers

A small Bash watchdog that monitors **CPU, HDD (SATA and SAS), and NVMe temperatures** every 5 minutes and protects the server if it overheats. A short transcode spike does not trip it, and a two-hour probation window keeps it from restarting in a loop.

> **Testing note:** I built this for my own TrueNAS SCALE Jellyfin server, and that is the only setup I have tested. It is written for any Linux host that can run Docker. Run `--dry-run` first and confirm it reads your sensors.

## What it does

Run it every 5 minutes from cron. State is kept in `/tmp/thermal-watchdog.state`, so a reboot starts over at normal:

1. **Strike 1 (first redline):** Log a warning and wait. A brief Jellyfin transcode or ZFS scrub can clear on its own.
2. **Strike 2 (still redlining on the next run):** Save the names of containers that are running, stop them with `docker stop -t 30`, and enter cooldown. Containers that were already stopped are left alone.
3. **Cooldown (the next runs, about 5–10 minutes on the default schedule):**
   - Temperatures back in the healthy range: start only the containers this script stopped, then enter a **2-hour probation**.
   - Still at redline, or still warmer than the safe thresholds after two cooldown checks: run `sync` and power off.
4. **Probation:** Another redline in this window skips the strikes and powers off immediately. If the window ends without a new redline, the watchdog returns to normal.

### Default thresholds

| Sensor | Redline (trigger) | Healthy (safe to restart) |
| --- | --- | --- |
| CPU (`Package id 0`, `Tctl` / `Tdie`, or the hottest thermal zone under 150°C) | `>= 90°C` | `<= 75°C` |
| HDDs (`/dev/sd*`, SATA and SAS; sleeping drives are not woken) | `>= 55°C` | `<= 48°C` |
| NVMe (`/dev/nvme*n*`; partitions are skipped) | `>= 75°C` | `<= 65°C` |

A sensor is healthy at the safe value. It counts as warm only when it is strictly above that value. See [Configuration](#configuration) to change the numbers.

## Requirements

Run the script as **root**. It needs root to read SMART data, stop containers, and power off.

- Bash 4 or newer (`mapfile`)
- `smartctl` from [smartmontools](https://www.smartmontools.org/), for drive temperatures
- `sensors` from [lm-sensors](https://github.com/lm-sensors/lm-sensors) (optional; CPU temperature falls back to `/sys/class/thermal`)
- Docker (optional; without it the script still watches temperatures and can power off)

TrueNAS SCALE already includes `smartctl`. It does not ship `lm-sensors`, and `apt` is disabled there, so leave the CPU fallback in place. On Debian, Ubuntu, or Proxmox:

```bash
sudo apt update && sudo apt install -y smartmontools lm-sensors
```

## Install

```bash
git clone https://github.com/Machanicus/docker-thermal-watchdog.git
cd docker-thermal-watchdog
```

### TrueNAS SCALE

Keep the script on pool storage so an OS upgrade does not remove it. Replace `<pool>` with your pool name, such as `tank` or `media`:

```bash
sudo mkdir -p /mnt/<pool>/scripts
sudo cp thermal-watchdog.sh /mnt/<pool>/scripts/thermal-watchdog.sh
sudo chmod 755 /mnt/<pool>/scripts/thermal-watchdog.sh
```

To keep the log across reboots, set `LOG_FILE` to something on the pool, for example `/mnt/<pool>/scripts/thermal-watchdog.log`.

Dry run (reads sensors, changes nothing):

```bash
sudo /mnt/<pool>/scripts/thermal-watchdog.sh --dry-run
```

A healthy read looks like this:

```text
DRY-RUN OK (stage=normal): CPU=39C sda=35C sdb=39C nvme0n1=42C
```

Then add a cron job under **System → Advanced Settings → Cron Jobs → Add**. The same screen is documented in [Managing Cron Jobs](https://www.truenas.com/docs/scale/25.10/scaletutorials/systemsettings/advanced/managecronjobsscale/) (TrueNAS 25.10, the current stable docs; open **System → Advanced Settings** on newer releases too).

| Field | Value |
| --- | --- |
| Description | `Thermal Redline Watchdog` |
| Command | `/mnt/<pool>/scripts/thermal-watchdog.sh` |
| Run As User | `root` |
| Schedule | Custom `*/5 * * * *` (every 5 minutes) |
| Hide Standard Output | Checked. Normal runs log to `LOG_FILE` and stay quiet on stdout. |
| Hide Standard Error | Unchecked, so a failed run can be mailed. |
| Enabled | Checked |

`smartctl` errors are discarded inside the script, so an idle drive in standby does not send mail every 5 minutes.

### Other Linux hosts

```bash
sudo install -m 755 thermal-watchdog.sh /usr/local/sbin/thermal-watchdog.sh
sudo /usr/local/sbin/thermal-watchdog.sh --dry-run
sudo crontab -e
```

```cron
*/5 * * * * /usr/local/sbin/thermal-watchdog.sh
```

Jellyfin installed as a systemd service is not a container, so the Docker stop/start path does not touch it. Add `systemctl stop jellyfin` next to the `docker stop` calls in `stop_running_containers` and `graceful_poweroff`, and `systemctl start jellyfin` next to the `docker start` loop in the cooldown recovery branch.

## Configuration

Defaults are at the top of `thermal-watchdog.sh`. Each name is also an environment variable:

| Variable | Default | Meaning |
| --- | --- | --- |
| `CPU_MAX` | `90` | CPU redline (°C) |
| `HDD_MAX` | `55` | HDD redline (°C) |
| `NVME_MAX` | `75` | NVMe redline (°C) |
| `CPU_SAFE` | `75` | CPU at or below this is healthy |
| `HDD_SAFE` | `48` | HDD at or below this is healthy |
| `NVME_SAFE` | `65` | NVMe at or below this is healthy |
| `PROBATION_SECS` | `7200` | Probation length after a recovery (2 hours) |
| `LOG_FILE` | `/var/log/thermal-watchdog.log` | Log path. Copied to `LOG_FILE.old` once it passes 512 KB. |

Crontab example:

```cron
CPU_MAX=85
HDD_MAX=50
*/5 * * * * /usr/local/sbin/thermal-watchdog.sh
```

On TrueNAS the Command field is a single line, so put the variables in front of the script:

```bash
CPU_MAX=85 HDD_MAX=50 /mnt/<pool>/scripts/thermal-watchdog.sh
```

`--dry-run` prints the line it would have logged. It does not stop containers or power off.

The log stays quiet while temperatures are fine. Lines are written when the stage changes, and on every dry run.

## License

[MIT](LICENSE) © 2026 Bryan Kelly
