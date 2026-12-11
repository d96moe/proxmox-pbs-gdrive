#!/bin/bash
# =============================================================================
# backup-pve-config.sh
# Daily backup of Proxmox host configuration to Google Drive
#
# Backs up:
#   - /etc/pve/          Proxmox cluster config, VM configs, storage config
#   - /etc/network/      Network interfaces
#   - /etc/hosts, /etc/hostname, /etc/resolv.conf
#   - /etc/fstab         Mount points (incl /mnt/pbs)
#   - /root/.config/rclone/   rclone config + Google Drive OAuth token
#   - /etc/resticprofile/     restic profiles + password file
#   - /usr/local/bin/    Our custom scripts
#   - /boot/firmware/config.txt  Pi5 kernel config (4k page-size setting)
#   - /etc/pve-agent/    PVE agent config (tokens, PBS connection)
#   - /opt/pve-agent/*.py  PVE agent source (venv excluded — recreatable)
#   - /etc/systemd/system/pve-agent.service  Systemd unit
#   - golden-image-sync.sh + .service/.timer  (CI golden image -> own Drive)
#   - backup-scope-guard.sh + .service/.timer (backup jobs: no CI guests, none missing)
#     (its notification targets/matchers/templates live in /etc/pve, already included)
#   - EXTRA_CONFIG_PATHS from config.env: host-specific additions (for example
#     a reverse proxy, firewall rules, a sysctl drop-in) — restore-3-pve.sh
#     reinstalls EXTRA_PACKAGES, puts these paths back and starts EXTRA_SERVICES
#
# Prunes config tarballs to match restic snapshot dates — so every kept
# tarball has a corresponding restic snapshot to restore from.
# =============================================================================

set -euo pipefail

CONFIG_FILE="/etc/proxmox-backup-restore/config.env"
if [ ! -f "${CONFIG_FILE}" ]; then
    echo "ERROR: ${CONFIG_FILE} not found"
    exit 1
fi
source "${CONFIG_FILE}"

if [ ! -f "${CONFIG_ENCRYPT_PASSWORD_FILE:-}" ]; then
    echo "ERROR: CONFIG_ENCRYPT_PASSWORD_FILE not set or file not found: '${CONFIG_ENCRYPT_PASSWORD_FILE:-}'"
    echo "  Create it: openssl rand -base64 32 > ${CONFIG_ENCRYPT_PASSWORD_FILE:-/etc/resticprofile/config-encrypt-password} && chmod 600 ${CONFIG_ENCRYPT_PASSWORD_FILE:-/etc/resticprofile/config-encrypt-password}"
    exit 1
fi

GDRIVE_CONFIG_PATH="${RESTICPROFILE_GDRIVE_REMOTE}:bu/${GDRIVE_CONFIG_FOLDER}"
TIMESTAMP=$(date +%Y-%m-%d)
TARBALL="/tmp/pve-config-${TIMESTAMP}.tar.gz"
ENCRYPTED="${TARBALL}.enc"

echo "=== Backing up Proxmox host config to Google Drive ==="
echo "    Destination: ${GDRIVE_CONFIG_PATH}"

# Checkpoint SQLite WAL into the main database before archiving.
# pmxcfs may have recent writes only in the WAL file; without this the
# backup captures a stale config.db that is missing recent changes.
sqlite3 /var/lib/pve-cluster/config.db "PRAGMA wal_checkpoint(FULL);" >/dev/null 2>&1 || true

# Host-specific extras (space-separated absolute paths, no spaces inside a path).
# A configured path that is missing is a config error worth seeing every night,
# not something to drop silently from the DR set.
read -ra EXTRA_PATHS <<< "${EXTRA_CONFIG_PATHS:-}"
for p in "${EXTRA_PATHS[@]}"; do
    if [ -e "${p}" ] || [ -L "${p}" ]; then
        echo "    Extra: ${p}"
    else
        echo "    WARNING: EXTRA_CONFIG_PATHS entry not found on this host: ${p}"
    fi
done

# Create tarball of critical config files
# /boot/firmware/config.txt is Pi5-specific — harmless to include on x86 (will just be missing)
tar -czf "${TARBALL}" \
    /var/lib/pve-cluster/config.db \
    /etc/pve/ \
    /etc/network/interfaces \
    /etc/hosts \
    /etc/hostname \
    /etc/resolv.conf \
    /etc/fstab \
    /root/.config/rclone/ \
    /etc/resticprofile/ \
    /usr/local/bin/stop-proxmox-backup.sh \
    /usr/local/bin/backup-pve-config.sh \
    /etc/proxmox-backup-restore/ \
    /etc/pve-agent/ \
    $(find /opt/pve-agent -maxdepth 1 -name '*.py' 2>/dev/null) \
    /etc/systemd/system/pve-agent.service \
    /usr/local/bin/golden-image-sync.sh \
    /etc/systemd/system/golden-image-sync.service \
    /etc/systemd/system/golden-image-sync.timer \
    /usr/local/bin/backup-scope-guard.sh \
    /etc/systemd/system/backup-scope-guard.service \
    /etc/systemd/system/backup-scope-guard.timer \
    /boot/firmware/config.txt \
    "${EXTRA_PATHS[@]}" \
    2>/dev/null || true

echo "    Tarball size: $(du -sh ${TARBALL} | cut -f1)"

# Encrypt tarball before upload
openssl enc -aes-256-cbc -pbkdf2 \
    -in "${TARBALL}" -out "${ENCRYPTED}" \
    -pass file:"${CONFIG_ENCRYPT_PASSWORD_FILE}"
rm -f "${TARBALL}"
echo "    Encrypted: pve-config-${TIMESTAMP}.tar.gz.enc"

# Upload to Google Drive
rclone copy "${ENCRYPTED}" "${GDRIVE_CONFIG_PATH}/"
echo "    Uploaded: pve-config-${TIMESTAMP}.tar.gz.enc"
rm -f "${ENCRYPTED}"

# Prune config tarballs: keep only dates that match a live restic snapshot.
# restic forget has already run before this script (04:30 vs 05:00), so the
# snapshot list reflects the final retention policy.
# Always keep today's tarball even if the restic query fails or today's
# snapshot hasn't landed yet.
echo "    Pruning config tarballs to match restic snapshot dates..."

RESTIC_DATES=$(restic \
    --repo "rclone:${RESTICPROFILE_GDRIVE_REMOTE}:${RESTICPROFILE_GDRIVE_PATH}" \
    --password-file "${RESTIC_PASSWORD_FILE}" \
    --no-lock \
    snapshots --json 2>/dev/null \
  | python3 -c "
import sys, json
try:
    snapshots = json.load(sys.stdin)
    dates = {s['time'][:10] for s in snapshots}
    print('\n'.join(sorted(dates)))
except Exception:
    pass" 2>/dev/null || true)

if [ -z "${RESTIC_DATES}" ]; then
    echo "    WARNING: could not query restic snapshots — skipping tarball prune"
else
    KEEP_DATES="${RESTIC_DATES}"$'\n'"${TIMESTAMP}"

    rclone lsf "${GDRIVE_CONFIG_PATH}/" --include "pve-config-*.tar.gz.enc" \
        | while read -r fname; do
            fdate="${fname#pve-config-}"
            fdate="${fdate%.tar.gz.enc}"
            if ! printf '%s\n' ${KEEP_DATES} | grep -qx "${fdate}"; then
                echo "    Removing: ${fname} (no matching restic snapshot)"
                rclone delete "${GDRIVE_CONFIG_PATH}/${fname}"
            fi
        done
fi

echo "=== Proxmox config backup complete ==="
