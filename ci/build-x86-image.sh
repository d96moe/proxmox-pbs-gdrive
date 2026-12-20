#!/bin/bash
# =============================================================================
# ci/build-x86-image.sh — build the disk image of the x86_64 CI template (9001)
#
# Runs OFFLINE on the CI builder VM as root. It needs no access to the PVE host
# and no token: it only produces an image file. ci/publish-template.sh (from the
# private CI tooling repo) uploads and imports it through the least-privilege
# PVE API; the weekly job is ci/Jenkinsfile.template-refresh.
#
# Result: ${OUT_DIR}/restore-test-ci.qcow2 (16G virtual, compressed qcow2) and
# ${OUT_DIR}/restore-test-ci.env (what went into it). The image is current
# Debian stable x86_64 (codename resolved dynamically, not pinned) with Proxmox
# VE installed from the pve-no-subscription repo. No PBS: restore-1-install.sh
# installs it during CI.
#
# How (libguestfs, no VM is booted; the old script booted a VM and used ssh):
#   1. download the genericcloud image, verify SHA512SUMS
#   2. virt-resize to ${DISK_SIZE} (root partition expanded, so apt has room)
#   3. virt-customize: static CI network config (bridge vmbr0 on eth0 with
#      net.ifnames=0), cloud-init disabled completely (PVE owns hostname,
#      /etc/hosts and network; SSH host keys made at build), Proxmox VE repo,
#      dist-upgrade, `apt-get install proxmox-ve`, enterprise repos removed,
#      Jenkins key as root's authorized_keys, cloud-init state + machine-id reset
#   The boot check (pvesh get /version over ssh), turning the authorized_keys
#   symlink that pve-cluster creates on its first boot back into a real file, and
#   the final cloud-init reset happen in ci/verify-x86-template.sh, which the
#   publish step runs on the booted staging VM.
#
# Env:
#   JENKINS_PUBKEY  (required) public key for root's authorized_keys
#   VM_IP           (required) fixed IP of CI clones of this template
#   GATEWAY         (required) its default gateway
#   NAMESERVER      default 8.8.8.8
#   DISK_SIZE       default 16G
#   WORK_DIR        default /srv/ci-build/x86-template
#   OUT_DIR         default /srv/ci-build/out/x86
#   IMAGE_BASE      override the cloud image directory URL (tests)
# Exit: 0 built, 1 failed, 2 usage.
# =============================================================================

set -euo pipefail

JENKINS_PUBKEY="${JENKINS_PUBKEY:-}"
VM_IP="${VM_IP:-}"
GATEWAY="${GATEWAY:-}"
NAMESERVER="${NAMESERVER:-8.8.8.8}"
DISK_SIZE="${DISK_SIZE:-16G}"
WORK_DIR="${WORK_DIR:-/srv/ci-build/x86-template}"
OUT_DIR="${OUT_DIR:-/srv/ci-build/out/x86}"
OUT_NAME="restore-test-ci"
GUEST_HOSTNAME="restore-ci"

# ── Input validation ──────────────────────────────────────────────────────────
if [ -z "${JENKINS_PUBKEY}" ] || [ -z "${VM_IP}" ] || [ -z "${GATEWAY}" ]; then
    echo "ERROR: JENKINS_PUBKEY, VM_IP and GATEWAY are required" >&2
    exit 2
fi
case "${JENKINS_PUBKEY}" in
    ssh-*|ecdsa-*|sk-*) ;;
    *) echo "ERROR: JENKINS_PUBKEY does not look like an SSH public key" >&2; exit 2 ;;
esac
if [ "$(printf '%s\n' "${JENKINS_PUBKEY}" | wc -l)" -ne 1 ]; then
    echo "ERROR: JENKINS_PUBKEY must be a single line" >&2
    exit 2
fi
ipre='^[0-9]{1,3}(\.[0-9]{1,3}){3}$'
for v in VM_IP GATEWAY NAMESERVER; do
    [[ ${!v} =~ $ipre ]] || { echo "ERROR: $v is not an IPv4 address: ${!v}" >&2; exit 2; }
done
[[ ${DISK_SIZE} =~ ^[0-9]+G$ ]] || { echo "ERROR: DISK_SIZE must look like 16G" >&2; exit 2; }

# ── Tooling ───────────────────────────────────────────────────────────────────
if ! command -v virt-customize >/dev/null 2>&1 || ! command -v virt-resize >/dev/null 2>&1; then
    echo "=== Installing libguestfs-tools ==="
    DEBIAN_FRONTEND=noninteractive apt-get install -y -qq libguestfs-tools
fi
command -v qemu-img >/dev/null 2>&1 || DEBIAN_FRONTEND=noninteractive apt-get install -y -qq qemu-utils
export LIBGUESTFS_BACKEND=direct

mkdir -p "${WORK_DIR}" "${OUT_DIR}"
cd "${WORK_DIR}"

# Only plain files live in the work dir (nothing is mounted on the host), but
# keep the safe pattern anyway: never cross a mount point, clean on signals too.
# shellcheck disable=SC2317  # invoked via trap
cleanup() {
    local rc=$?
    trap - EXIT
    cd /
    rm -rf --one-file-system "${WORK_DIR:?}/tmp-build" 2>/dev/null || true
    exit "${rc}"
}
trap cleanup EXIT
trap 'exit 143' TERM
trap 'exit 130' INT
trap 'exit 129' HUP

rm -rf --one-file-system "${WORK_DIR:?}/tmp-build"
mkdir -p "${WORK_DIR}/tmp-build"
cd "${WORK_DIR}/tmp-build"

# ── Resolve + download + verify ───────────────────────────────────────────────
# Codename resolved dynamically so the template follows whatever Debian calls
# "stable", including future major bumps.
echo "=== Step 1: Resolve current Debian stable + image filename ==="
DEBIAN_CODENAME=$(curl -fsSL --retry 5 --retry-all-errors --retry-delay 10 https://deb.debian.org/debian/dists/stable/Release | awk '/^Codename:/{print $2}')
[ -n "${DEBIAN_CODENAME}" ] || { echo "ERROR: could not resolve current Debian stable codename" >&2; exit 1; }
IMAGE_BASE="${IMAGE_BASE:-https://cloud.debian.org/images/cloud/${DEBIAN_CODENAME}/latest}"
IMAGE_FILENAME=$(curl -fsSL --retry 5 --retry-all-errors --retry-delay 10 "${IMAGE_BASE}/" \
    | grep -oE 'debian-[0-9]+-genericcloud-amd64\.qcow2' | sort -u | head -1)
[ -n "${IMAGE_FILENAME}" ] || { echo "ERROR: no genericcloud-amd64 image for ${DEBIAN_CODENAME}" >&2; exit 1; }
echo "Debian ${DEBIAN_CODENAME}, image ${IMAGE_FILENAME}"

echo "=== Step 2: Download + verify SHA512 ==="
curl -fsSL --retry 5 --retry-all-errors --retry-delay 10 -o SHA512SUMS "${IMAGE_BASE}/SHA512SUMS"
curl -fsSL --retry 5 --retry-all-errors --retry-delay 10 -o "${IMAGE_FILENAME}" "${IMAGE_BASE}/${IMAGE_FILENAME}"
grep " ${IMAGE_FILENAME}\$" SHA512SUMS | sha512sum -c -

# ── Resize (expands the root partition so apt has room) ───────────────────────
echo "=== Step 3: virt-resize to ${DISK_SIZE} ==="
qemu-img create -f qcow2 work.qcow2 "${DISK_SIZE}" >/dev/null
virt-resize --quiet --expand /dev/sda1 "${IMAGE_FILENAME}" work.qcow2
rm -f "${IMAGE_FILENAME}"

# ── Files for inside the image ────────────────────────────────────────────────
printf '%s\n' "${JENKINS_PUBKEY}" > jenkins_ci.pub
cat > ci-vars.env <<EOF
VM_IP=${VM_IP}
GATEWAY=${GATEWAY}
NAMESERVER=${NAMESERVER}
GUEST_HOSTNAME=${GUEST_HOSTNAME}
EOF

cat > in-image-setup.sh <<'INNER'
#!/bin/bash
set -euo pipefail
export DEBIAN_FRONTEND=noninteractive
# shellcheck disable=SC1091
. /tmp/ci-vars.env

# No service may start inside the build chroot.
printf '#!/bin/sh\nexit 101\n' > /usr/sbin/policy-rc.d
chmod +x /usr/sbin/policy-rc.d

# Hostname must resolve to the clone's own IP (pve-cluster needs it).
echo "${GUEST_HOSTNAME}" > /etc/hostname
grep -qF "${VM_IP} ${GUEST_HOSTNAME}" /etc/hosts || echo "${VM_IP} ${GUEST_HOSTNAME}.local ${GUEST_HOSTNAME}" >> /etc/hosts
# cloud-init OFF, same rule as restore-1-install.sh: once PVE is installed, PVE owns
# hostname, /etc/hosts and network. PVE's cloud-init user-data sets manage_etc_hosts
# (and beats any cloud.cfg.d override, arm64 #307/#309), so cloud-init would re-render
# /etc/hosts on every boot with 127.0.1.1 -> pmxcfs refuses it, pve-cluster never
# starts and the boot hangs on pve-sdn-commit (template-refresh #38/#39). The image
# needs nothing from cloud-init: static network above, Jenkins key baked in below.
touch /etc/cloud/cloud-init.disabled

# Classic eth0 naming: every clone gets a fresh MAC, so a predictable name bound
# to the template's MAC would never match again.
sed -i 's/^GRUB_CMDLINE_LINUX_DEFAULT="\(.*\)"/GRUB_CMDLINE_LINUX_DEFAULT="\1 net.ifnames=0 biosdevname=0"/' /etc/default/grub
grep -q 'net.ifnames=0' /etc/default/grub || { echo "ERROR: net.ifnames=0 not set in /etc/default/grub" >&2; exit 1; }

# proxmox-ve brings ifupdown2, which manages the NIC. PVE's own default sets
# eth0 to "manual" and expects a bridge on top; without vmbr0, restoring an LXC
# from a PBS backup fails ("bridge 'vmbr0' does not exist").
mkdir -p /etc/network/interfaces.d
cat > /etc/network/interfaces.d/50-ci-static <<EOF
auto vmbr0
iface vmbr0 inet static
    address ${VM_IP}/24
    gateway ${GATEWAY}
    bridge-ports eth0
    bridge-stp off
    bridge-fd 0
EOF
[ -f /etc/network/interfaces ] || echo "source-directory /etc/network/interfaces.d" > /etc/network/interfaces
grep -qF "source-directory /etc/network/interfaces.d" /etc/network/interfaces || echo "source-directory /etc/network/interfaces.d" >> /etc/network/interfaces

# cloud-init must not touch the network (it cannot apply an ifupdown config).
mkdir -p /etc/cloud/cloud.cfg.d
echo "network: {config: disabled}" > /etc/cloud/cloud.cfg.d/99-disable-network-config.cfg

# ifupdown2 (not networkd) manages eth0, so wait-online would stall boot ~2 min.
systemctl mask systemd-networkd-wait-online.service

# Proxmox VE repo (no-subscription); codename from this image's os-release. If
# Proxmox has no repo for a brand-new Debian codename yet, this fails loudly.
. /etc/os-release
echo "Guest OS codename: ${VERSION_CODENAME}"
curl -fsSL --retry 5 --retry-all-errors --retry-delay 10 "https://enterprise.proxmox.com/debian/proxmox-release-${VERSION_CODENAME}.gpg" \
    -o "/etc/apt/trusted.gpg.d/proxmox-release-${VERSION_CODENAME}.gpg"
echo "deb [arch=amd64] http://download.proxmox.com/debian/pve ${VERSION_CODENAME} pve-no-subscription" \
    > /etc/apt/sources.list.d/pve-install-repo.list

# grub-pc's postinst asks which disk to write the boot sector to. The boot
# sector of the cloud image is already in place and the device name inside the
# build appliance means nothing for the VM, so skip the install step.
echo "grub-pc grub-pc/install_devices multiselect" | debconf-set-selections
echo "grub-pc grub-pc/install_devices_empty boolean true" | debconf-set-selections

apt-get update -qq
apt-get dist-upgrade -qq -y
apt-get install -y proxmox-ve

# The enterprise repo files are conffiles of pve packages: remove them AFTER the
# install (before, dpkg recreates them), or every later apt-get gets a 401.
rm -f /etc/apt/sources.list.d/*enterprise*

update-grub

# Real authorized_keys file (pve-cluster turns it into a symlink into /etc/pve on
# the first boot; verify-x86-template.sh turns it back).
mkdir -p /root/.ssh
chmod 700 /root/.ssh
rm -f /root/.ssh/authorized_keys
cp /tmp/jenkins_ci.pub /root/.ssh/authorized_keys
chmod 600 /root/.ssh/authorized_keys

# resolv.conf: ifupdown2's dns-nameservers needs resolvconf, which is not
# installed, and systemd-resolved is never fed. Write it directly (done last:
# the build itself needs the appliance's resolver above).
# NOTE: writing /etc/resolv.conf here does NOT stick: virt-customize restores the
# guest's original file (the systemd-resolved stub symlink) after --run. With
# cloud-init disabled nothing else feeds resolved an upstream, so clones had no DNS
# at all (proxmox-ci-backup #296 / proxmox-ci-dr #75). Configure resolved itself.
mkdir -p /etc/systemd/resolved.conf.d
printf '[Resolve]\nDNS=%s\n' "${NAMESERVER}" > /etc/systemd/resolved.conf.d/50-ci-dns.conf

# Unique-per-clone state.
cloud-init clean --logs --seed || true
# cloud-init is disabled, so nothing creates SSH host keys on first boot; make them
# now. All CI clones share them (throwaway VMs; CI ssh uses StrictHostKeyChecking=no).
ssh-keygen -A
ls /etc/ssh/ssh_host_ed25519_key >/dev/null || { echo "ERROR: no SSH host keys" >&2; exit 1; }
[ -e /etc/cloud/cloud-init.disabled ] || { echo "ERROR: cloud-init not disabled" >&2; exit 1; }
truncate -s0 /etc/machine-id
rm -f /var/lib/dbus/machine-id
apt-get clean
rm -rf /var/lib/apt/lists/*
rm -f /usr/sbin/policy-rc.d /tmp/ci-vars.env /tmp/jenkins_ci.pub
echo "Proxmox VE installed in the image"
INNER

# ── Customize ─────────────────────────────────────────────────────────────────
echo "=== Step 4: virt-customize (install Proxmox VE offline) ==="
# --run would feed the script text to `sh -c` (dash, ignoring the shebang; Debian 12's dash
# has no `set -o pipefail`), so upload it and run it with bash explicitly.
# shellcheck disable=SC2016  # $rc must expand inside the guest
virt-customize -a work.qcow2 --network \
    --upload ci-vars.env:/tmp/ci-vars.env \
    --upload jenkins_ci.pub:/tmp/jenkins_ci.pub \
    --upload in-image-setup.sh:/tmp/in-image-setup.sh \
    --run-command 'bash /tmp/in-image-setup.sh; rc=$?; rm -f /tmp/in-image-setup.sh; exit $rc'

# ── Result ────────────────────────────────────────────────────────────────────
echo "=== Step 5: Compress to ${OUT_DIR}/${OUT_NAME}.qcow2 ==="
qemu-img convert -O qcow2 -c work.qcow2 "${OUT_DIR}/${OUT_NAME}.qcow2.tmp"
mv -f "${OUT_DIR}/${OUT_NAME}.qcow2.tmp" "${OUT_DIR}/${OUT_NAME}.qcow2"
cat > "${OUT_DIR}/${OUT_NAME}.env" <<EOF
DEBIAN_CODENAME=${DEBIAN_CODENAME}
IMAGE_FILENAME=${IMAGE_FILENAME}
DISK_SIZE=${DISK_SIZE}
BUILT_AT=$(date -u +%Y-%m-%dT%H:%MZ)
EOF

echo ""
echo "=== Image built ==="
qemu-img info "${OUT_DIR}/${OUT_NAME}.qcow2" | sed -n '1,4p'
du -h "${OUT_DIR}/${OUT_NAME}.qcow2" | awk '{print "  on disk: "$1}'
echo "  Next: ci/Jenkinsfile.template-refresh publishes it (publish-template.sh, PVE API token) as template 9001"
