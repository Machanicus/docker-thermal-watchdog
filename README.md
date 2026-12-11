# Thermal Watchdog for Jellyfin / Docker Home Servers

A lightweight, zero-dependency Bash watchdog that monitors **CPU, HDD (SATA & SAS), and NVMe temperatures** every 5 minutes and automatically protects your server if it overheats—without false-triggering on brief transcode spikes or getting stuck in an endless restart loop.

> **Testing note:** I built this for my own TrueNAS SCALE Jellyfin server, and that's all I've explicitly tested it on so far. It's written to be portable for any Linux/Docker server, so run `--dry-run` first to confirm it reads your sensors cleanly.

## What It Does

Runs every 5 minutes via cron and follows a four-stage state machine:

1. **Strike 1 (0 min redline):** Logs a warning and waits. Brief Jellyfin transcode or ZFS scrub spikes clear naturally without interrupting playback.
2. **Strike 2 (5 min sustained redline):** Saves the exact list of currently running Docker containers (including Jellyfin, *arr apps, Frigate, etc.), stops them cleanly (`docker stop -t 30`) to shed heat, and enters cooldown. Intentionally stopped containers are never touched.
3. **Cooldown check (5–10 min later):**
   - If temperatures drop back to healthy levels, it restarts **only** the containers it stopped and enters a **2-hour probation**.
   - If temperatures are still redlining—or fail to cool down after 10 minutes with containers stopped—it runs `sync` and gracefully powers off the server.
4. **2-Hour Probation (anti-cycling):** If the server redlines again at any point during those 2 hours, it skips all retries and goes straight to stopping containers + graceful power-off so your hardware never heat-cycles endlessly.

### Default Thresholds

| Sensor | Redline (Trigger) | Safe to Restart (Cooldown) |
|---|---|---|
| CPU (`Package id 0` / `Tctl` / thermal zone fallback) | `>= 90°C` | `<= 75°C` |
| HDDs (`/dev/sd*`, SATA & SAS, skips sleeping drives) | `>= 55°C` | `<= 48°C` |
| NVMe (`/dev/nvme*`) | `>= 75°C` | `<= 65°C` |

All thresholds and `LOG_FILE` can be edited at the top of `thermal-watchdog.sh` or overridden with environment variables.

---

## Install Instructions

### Prerequisites
Make sure `smartmontools` (and optionally `lm-sensors`) are installed—both are already included on TrueNAS SCALE:

```bash
# Debian / Ubuntu / Proxmox
sudo apt update && sudo apt install -y lm-sensors smartmontools
```

### Option A: TrueNAS SCALE (Jellyfin / Docker Apps)

1. Put the script on persistent pool storage so it survives TrueNAS OS updates (replace `<pool>` with your pool name, e.g. `media` or `tank`):
   ```bash
   sudo mkdir -p /mnt/<pool>/scripts
   sudo cp thermal-watchdog.sh /mnt/<pool>/scripts/thermal-watchdog.sh
   sudo chmod 755 /mnt/<pool>/scripts/thermal-watchdog.sh
   ```
2. Optional: edit `LOG_FILE` near the top of the script to `/mnt/<pool>/scripts/thermal-watchdog.log` so logs also persist across reboots.
3. Test it with a dry run (reads every sensor, changes nothing):
   ```bash
   sudo /mnt/<pool>/scripts/thermal-watchdog.sh --dry-run
   ```
   You should see a line like:
   `DRY-RUN OK (stage=normal): CPU=39C sda=35C sdb=39C nvme0n1=42C`
4. Add a native TrueNAS Cron Job in **System → Advanced Settings → Cron Jobs → Add**:
   - **Description:** `Thermal Redline Watchdog`
   - **Command:** `/mnt/<pool>/scripts/thermal-watchdog.sh`
   - **Run As User:** `root`
   - **Schedule:** Custom `*/5 * * * *` (every 5 minutes)
   - **Hide Standard Output:** Checked (logs go to `LOG_FILE` only when something happens)

### Option B: Standard Linux (Ubuntu / Debian Jellyfin Server)

1. Install the script:
   ```bash
   sudo install -m 755 thermal-watchdog.sh /usr/local/sbin/thermal-watchdog.sh
   ```
2. Run a dry-run test:
   ```bash
   sudo /usr/local/sbin/thermal-watchdog.sh --dry-run
   ```
3. Add a root cron job (`sudo crontab -e`):
   ```cron
   */5 * * * * /usr/local/sbin/thermal-watchdog.sh
   ```

> **Note for bare-metal (non-Docker) Jellyfin installs:** If Jellyfin runs as a `systemd` service instead of Docker, add `systemctl stop jellyfin` next to `docker stop` in Strike 2 and `systemctl start jellyfin` in the Recovery block.

## License

MIT
