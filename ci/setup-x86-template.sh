#!/bin/bash
# =============================================================================
# ci/setup-x86-template.sh — (Re)build the x86_64 CI template VM
#
# Creates template VM 9001: current Debian stable x86_64 (resolved
# dynamically, not pinned to a codename) with Proxmox VE installed.
# No PBS — restore-1-install.sh installs it during CI.
#
# Destructive/idempotent: destroys and recreates VM 9001 from scratch, so
# re-running it is exactly how the template gets refreshed. Run directly on
# the PVE host, or via the Jenkins job proxmox-ci-template-refresh
# (ci/Jenkinsfile.template-refresh), which runs this weekly, before the other
# weekly/daily CI jobs that clone this template.
#   bash ci/setup-x86-template.sh
#
# What it does:
#   1. Resolve current Debian stable codename, download that x86_64 cloud image
#   2. Create VM 9001 with OS disk + PBS data disk + cloud-init
#   3. Boot VM, install Proxmox VE (official repo)
#   4. Reset cloud-init state (so clones get a real first boot, not a
#      "already provisioned" skip that leaves networking down)
#   5. Shut down, convert to template
#
# Template is used by: proxmox-ci-backup, proxmox-ci-dr
# =============================================================================

set -euo pipefail

TEMPLATE_ID=9001
TEMPLATE_NAME="restore-test-ci"
VM_IP="192.168.9.251"
GATEWAY="192.168.9.1"
STORAGE="local-lvm"
SSH_OPTS="-o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o BatchMode=yes -o ConnectTimeout=5 -i /var/lib/jenkins/.ssh/id_ed25519"

# Debian x86_64 cloud image — codename resolved dynamically below, not
# hardcoded, so this template always follows whatever Debian currently
# calls "stable" (including future major bumps) rather than being pinned
# to the release that existed when this script was written.
echo "=== Step 1: Resolve current Debian stable codename + image filename ==="
DEBIAN_CODENAME=$(curl -fsSL https://deb.debian.org/debian/dists/stable/Release | awk '/^Codename:/{print $2}')
[ -z "${DEBIAN_CODENAME}" ] && { echo "ERROR: could not resolve current Debian stable codename"; exit 1; }
echo "Current Debian stable: ${DEBIAN_CODENAME}"

IMAGE_FILENAME=$(curl -fsSL "https://cloud.debian.org/images/cloud/${DEBIAN_CODENAME}/latest/" \
    | grep -oE 'debian-[0-9]+-genericcloud-amd64\.qcow2' | sort -u | head -1)
[ -z "${IMAGE_FILENAME}" ] && { echo "ERROR: could not find a genericcloud-amd64 image for ${DEBIAN_CODENAME}"; exit 1; }
echo "Image: ${IMAGE_FILENAME}"

IMAGE_URL="https://cloud.debian.org/images/cloud/${DEBIAN_CODENAME}/latest/${IMAGE_FILENAME}"
IMAGE_PATH="/var/lib/vz/template/iso/${IMAGE_FILENAME}"

# Jenkins SSH pubkey — copy from LXC 200 before running this script:
#   pct exec 200 -- cat /var/lib/jenkins/.ssh/id_ed25519.pub > /root/.ssh/jenkins_ci.pub
JENKINS_PUBKEY_FILE="/root/.ssh/jenkins_ci.pub"
[ -f "${JENKINS_PUBKEY_FILE}" ] || { echo "ERROR: Jenkins pubkey not found at ${JENKINS_PUBKEY_FILE}"; exit 1; }

# =============================================================================
echo "=== Step 2: Download ${IMAGE_FILENAME} ==="
# =============================================================================
# Always re-fetch — this script is re-run weekly to keep the template current,
# so a cached copy would defeat the point.
wget --progress=dot:giga -O "${IMAGE_PATH}" "${IMAGE_URL}"

# =============================================================================
echo "=== Step 3: Destroy existing VM ${TEMPLATE_ID} if present ==="
# =============================================================================
if qm status ${TEMPLATE_ID} &>/dev/null; then
    qm stop ${TEMPLATE_ID} 2>/dev/null || true
    sleep 3
    qm destroy ${TEMPLATE_ID} --purge 1
    echo "Removed existing VM ${TEMPLATE_ID}"
fi

# =============================================================================
echo "=== Step 4: Create x86_64 VM ==="
# =============================================================================
# cpuunits 50 (default 100; HA + the Windows daily driver have 200): CI yields the CPU under contention (2026-11-30).
qm create ${TEMPLATE_ID} \
    --cpuunits 50 \
    --name "${TEMPLATE_NAME}" \
    --cpu host \
    --cores 2 \
    --memory 2048 \
    --net0 virtio,bridge=vmbr1 \
    --ostype l26 \
    --scsihw virtio-scsi-pci \
    --serial0 socket \
    --vga serial0

# =============================================================================
echo "=== Step 5: Import cloud image as OS disk ==="
# =============================================================================
qm importdisk ${TEMPLATE_ID} "${IMAGE_PATH}" ${STORAGE}

# =============================================================================
echo "=== Step 6: Attach disks ==="
# =============================================================================
qm set ${TEMPLATE_ID} \
    --scsi0 ${STORAGE}:vm-${TEMPLATE_ID}-disk-0,discard=on \
    --boot order=scsi0

# Resize OS disk to 16G
qm resize ${TEMPLATE_ID} scsi0 16G

# PBS data disk — formatted fresh each CI run by the pipeline
qm set ${TEMPLATE_ID} --scsi1 ${STORAGE}:4,format=raw

# Cloud-init disk (ide2 — standard for x86_64 SeaBIOS VMs)
qm set ${TEMPLATE_ID} --ide2 ${STORAGE}:cloudinit,media=cdrom

# =============================================================================
echo "=== Step 7: Configure cloud-init ==="
# =============================================================================
TMPKEY=$(mktemp)
cat "${JENKINS_PUBKEY_FILE}" > "${TMPKEY}"
qm set ${TEMPLATE_ID} \
    --ciuser root \
    --cipassword "ci-template-root" \
    --ipconfig0 ip=${VM_IP}/24,gw=${GATEWAY} \
    --nameserver 8.8.8.8 \
    --sshkeys "${TMPKEY}"
rm -f "${TMPKEY}"

# =============================================================================
echo "=== Step 8: Boot VM and install Proxmox VE ==="
# =============================================================================
qm start ${TEMPLATE_ID}
echo "Waiting for SSH at ${VM_IP} (max 120s)..."
for i in $(seq 1 24); do
    ssh ${SSH_OPTS} root@${VM_IP} true 2>/dev/null && echo "SSH ready" && break
    echo "  attempt $i/24..."
    sleep 5
    [ "$i" -eq 24 ] && { echo "ERROR: VM did not become reachable"; qm stop ${TEMPLATE_ID}; exit 1; }
done

echo "Installing Proxmox VE on template VM..."
ssh ${SSH_OPTS} root@${VM_IP} bash -s << 'ENDSSH'
set -euo pipefail

# Cloud-init runs its own package install stage in the background right after
# boot, holding the dpkg/apt locks while it does. Waiting for the locks to be
# free at one point in time (below) isn't enough — dist-upgrade can trigger
# follow-up package hooks, and cloud-init can reacquire the lock again in the
# gap before the later proxmox-ve install, which is exactly what caused this
# script to fail once already ("held by process 1229 (apt-get)"). Block until
# cloud-init's entire bootstrap (including its own apt usage) is genuinely
# finished before this script touches apt at all, rather than racing it.
# `--wait` blocks until cloud-init is no longer running either way; exit 2
# means "done, but logged some recoverable error" (common and often benign on
# cloud images), not "still running" — under set -e that still aborted this
# whole script before it got anywhere. Only still-running (it wouldn't have
# returned) or a real hard failure matters for lock purposes, and cloud-init
# not running any more is exactly what we need regardless of its own verdict.
cloud-init status --wait || true

# Hostname — must resolve to itself for pve-cluster to start
HOSTNAME="restore-ci"
hostnamectl set-hostname "${HOSTNAME}"
grep -qF "192.168.9.251 ${HOSTNAME}" /etc/hosts || echo "192.168.9.251 ${HOSTNAME}.local ${HOSTNAME}" >> /etc/hosts

# Installing proxmox-ve below replaces /root/.ssh/authorized_keys with a
# symlink into /etc/pve/priv/authorized_keys (PVE's cluster-wide key store).
# pve-cluster.service never reaches quorum on a single-node CI VM, so
# /etc/pve is never mounted and that symlink dangles — breaking key auth for
# ANY new SSH connection from that point on, including within this same
# build (not just on later clones). Save the real key content now, while
# it's still a real file, so it can be restored after the symlink appears —
# all inside this one already-authenticated session, since a fresh
# connection made after the symlink exists can't authenticate at all.
cp /root/.ssh/authorized_keys /root/.ssh/authorized_keys.bak

# Every CI clone of this template uses the same fixed IP (192.168.9.251, CI VLAN 9), so
# there's no need for cloud-init to template per-instance network config —
# and on this image it's unreliable anyway: installing proxmox-ve pulls in
# ifupdown2, which claims eth0 and sets it "unmanaged" for systemd-networkd,
# but cloud-init's own network stage doesn't reliably apply an ifupdown-style
# config either, leaving eth0 down on every clone. Bake the static config
# directly into the template instead and disable cloud-init's network module
# entirely (same pattern already used for real installs — see
# restore-1-install.sh's "network: {config: disabled}").
#
# Also force classic "eth0" naming via net.ifnames=0: systemd's predictable
# network names bind eth0 to this VM's own MAC during the template's boot,
# but every clone gets a fresh MAC (full clone), so that binding never
# matches again and the device silently reappears as ensNN instead —
# static config referencing "eth0" then matches nothing on any clone.
sed -i 's/^GRUB_CMDLINE_LINUX_DEFAULT="\(.*\)"/GRUB_CMDLINE_LINUX_DEFAULT="\1 net.ifnames=0 biosdevname=0"/' /etc/default/grub
update-grub

# PVE's own default /etc/network/interfaces template (written when
# proxmox-ve installs, below) already sets eth0 to "manual" — it expects a
# bridge on top, not a directly-configured interface. Skipping the bridge
# (as an earlier version of this script did) leaves eth0 itself reachable,
# but breaks anything that needs vmbr0 to exist, like restoring an LXC
# container's network from a PBS backup ("bridge 'vmbr0' does not exist").
mkdir -p /etc/network/interfaces.d
cat > /etc/network/interfaces.d/50-ci-static << 'EOF'
auto vmbr0
iface vmbr0 inet static
    address 192.168.9.251/24
    gateway 192.168.9.1
    bridge-ports eth0
    bridge-stp off
    bridge-fd 0
EOF
# ifupdown2 isn't installed yet at this point (it lands as a proxmox-ve
# dependency below) — make sure the main interfaces file sources this
# directory, since a bare genericcloud image doesn't ship one.
[ -f /etc/network/interfaces ] || echo "source-directory /etc/network/interfaces.d" > /etc/network/interfaces
grep -qF "source-directory /etc/network/interfaces.d" /etc/network/interfaces || echo "source-directory /etc/network/interfaces.d" >> /etc/network/interfaces

# ifupdown2's "dns-nameservers" directive above needs the resolvconf package
# to actually reach /etc/resolv.conf, which isn't installed here — silently
# ignored otherwise. systemd-resolved's stub never gets populated either,
# since nothing feeds it without networkd/NetworkManager. Write resolv.conf
# directly instead.
rm -f /etc/resolv.conf
echo "nameserver 8.8.8.8" > /etc/resolv.conf

mkdir -p /etc/cloud/cloud.cfg.d
echo "network: {config: disabled}" > /etc/cloud/cloud.cfg.d/99-disable-network-config.cfg

# ifupdown2 (not networkd) manages eth0 here, so systemd-networkd-wait-online
# just blocks boot for ~2 minutes waiting on an interface it'll never manage,
# before giving up. Mask it so boot doesn't stall on every clone.
systemctl mask systemd-networkd-wait-online.service

# Add Proxmox VE repo (no-subscription) — read the codename from this
# guest's own /etc/os-release rather than hardcoding it, so it always
# matches whatever Debian release was actually just installed. If Proxmox
# hasn't published a repo for a brand new Debian codename yet, this fails
# loudly here rather than silently installing against a stale/wrong repo.
. /etc/os-release
echo "Guest OS codename: ${VERSION_CODENAME}"
curl -fsSL "https://enterprise.proxmox.com/debian/proxmox-release-${VERSION_CODENAME}.gpg" \
    -o "/etc/apt/trusted.gpg.d/proxmox-release-${VERSION_CODENAME}.gpg"
echo "deb [arch=amd64] http://download.proxmox.com/debian/pve ${VERSION_CODENAME} pve-no-subscription" \
    > /etc/apt/sources.list.d/pve-install-repo.list

# Fresh cloud image boots with its own apt-get running in the background
# (cloud-init package step) — wait for it to release the locks first.
# apt-get update needs the lists lock specifically, not just dpkg's.
while fuser /var/lib/dpkg/lock-frontend /var/lib/dpkg/lock /var/lib/apt/lists/lock >/dev/null 2>&1; do echo "  Waiting for apt lock..."; sleep 5; done
apt-get update -qq
DEBIAN_FRONTEND=noninteractive apt-get dist-upgrade -qq -y

# grub-pc's postinst asks (via debconf) which disk to install the boot
# sector to — normally preseeded by the Debian installer, but this VM's
# disk came from importing a cloud image directly, so that answer was
# never recorded. DEBIAN_FRONTEND=noninteractive doesn't supply a default
# here, it just fails outright ("You must correct your GRUB install
# devices before proceeding"). Preseed it to the actual OS disk.
#
# Use the stable by-id name of scsi0, not /dev/sda: the kernel doesn't
# guarantee sdX order between the two virtio-scsi disks. On 2026-11-01 the
# empty data disk (scsi1) came up as sda, grub-install found no filesystem
# there and the whole proxmox-ve install failed.
OS_DISK=/dev/disk/by-id/scsi-0QEMU_QEMU_HARDDISK_drive-scsi0
if [ ! -e "${OS_DISK}" ]; then
    echo "ERROR: ${OS_DISK} not found — disk layout changed?"; ls -l /dev/disk/by-id/; exit 1
fi
echo "  OS disk (scsi0) is $(readlink -f "${OS_DISK}")"
echo "grub-pc grub-pc/install_devices multiselect ${OS_DISK}" | debconf-set-selections
echo "grub-pc grub-pc/install_devices_empty boolean false" | debconf-set-selections

# Second guard, cheap insurance: dist-upgrade above can itself trigger
# follow-up package hooks that briefly reacquire the lock, even after the
# cloud-init --wait above already cleared its own usage.
while fuser /var/lib/dpkg/lock-frontend /var/lib/dpkg/lock /var/lib/apt/lists/lock >/dev/null 2>&1; do echo "  Waiting for apt lock..."; sleep 5; done
DEBIAN_FRONTEND=noninteractive apt-get install -y proxmox-ve

# Both enterprise repo files are conffiles shipped by the pve-manager/pve
# packages — removing them *before* install is pointless, dpkg just
# recreates them as part of a fresh install. Remove them after instead, or
# every subsequent apt-get (including restore-1-install.sh's on every
# clone) hits a 401 from the subscription-only enterprise repo. Glob
# instead of naming the exact file: Proxmox ships these as *.list on
# Bookworm but switched to deb822-format *.sources on Trixie — matching
# the glob restore-1-install.sh already uses for PBS's own enterprise file.
rm -f /etc/apt/sources.list.d/*enterprise*

echo "Proxmox VE installed OK"

# Restore the real key file over whatever proxmox-ve just replaced it with
# (symlink into /etc/pve, which is unmounted here and on every clone).
rm -f /root/.ssh/authorized_keys
mv /root/.ssh/authorized_keys.bak /root/.ssh/authorized_keys
chmod 600 /root/.ssh/authorized_keys
pvesh get /version

# This VM booted once already (to install PVE above), so cloud-init has
# already marked itself "done" for this instance-id on disk. Without
# clearing that state, every VM cloned from this template inherits the
# same already-provisioned instance-id and cloud-init skips re-running
# network config on first boot — leaving eth0 present but never brought up.
echo "Resetting cloud-init state so clones get a genuine first boot..."
cloud-init clean --logs --seed
rm -f /etc/machine-id
touch /etc/machine-id
ENDSSH

# =============================================================================
echo "=== Step 9: Shut down and convert to template ==="
# =============================================================================
qm shutdown ${TEMPLATE_ID}
echo "Waiting for VM to stop..."
for i in $(seq 1 30); do
    [ "$(qm status ${TEMPLATE_ID} | awk '{print $2}')" = "stopped" ] && break
    sleep 2
done

qm template ${TEMPLATE_ID}

# =============================================================================
echo "=== Step 10: Re-add to nightly-backup job ==="
# =============================================================================
# The --purge on this template's `qm destroy` step above strips its VMID from
# any backup job it was in — that's PVE's own documented purge behavior
# ("Remove VMID from configurations, like backup & replication jobs"), not a
# bug. Every template refresh silently drops this template's backup coverage
# unless we explicitly re-add it here. (Assumes a single vzdump job named
# nightly-backup, matching this host's current setup.)
CURRENT_VMIDS=$(pvesh get /cluster/backup --output-format json | grep -oP '"vmid":"\K[^"]*' | head -1)
if [ -z "${CURRENT_VMIDS}" ]; then
    echo "  WARNING: could not read nightly-backup job's vmid list, skipping re-add"
elif echo ",${CURRENT_VMIDS}," | grep -q ",${TEMPLATE_ID},"; then
    echo "  VMID ${TEMPLATE_ID} already in nightly-backup job"
else
    pvesh set /cluster/backup/nightly-backup --vmid "${CURRENT_VMIDS},${TEMPLATE_ID}"
    echo "  Added VMID ${TEMPLATE_ID} back to nightly-backup job"
fi

echo ""
echo "=== x86_64 template ${TEMPLATE_ID} (${TEMPLATE_NAME}) created ==="
echo "    Base OS:      Debian ${DEBIAN_CODENAME} x86_64 (cloud image)"
echo "    PVE:          installed (pve-no-subscription repo)"
echo "    PBS:          NOT pre-installed (tested by restore-1-install.sh in CI)"
echo "    IP:           ${VM_IP}"
echo "    OS disk:      scsi0 (16 GB)"
echo "    Data disk:    scsi1 (4 GB, formatted fresh each CI run by pipeline)"
echo "    (sdX names are not stable — address disks via /dev/disk/by-id/scsi-0QEMU_QEMU_HARDDISK_drive-scsiN)"
echo "    Used by:      proxmox-ci-backup and proxmox-ci-dr"
