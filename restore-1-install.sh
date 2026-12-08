#!/bin/bash
# =============================================================================
# restore-1-install.sh
# Step 1 (and Step 0 on arm64): Install Proxmox VE if needed, then install
# PBS, rclone, restic, resticprofile and prepare storage.
#
# Starting points:
#   x86_64:  Proxmox VE already installed from ISO. Run this script once.
#   aarch64: Fresh Debian Trixie on Raspberry Pi 5 (no PVE yet).
#            Run this script once → installs PVE → reboots.
#            Run it again after reboot → installs PBS + tools.
#
# Prerequisites:
#   - Run as root
#   - EDIT config.env BEFORE running this script!
#     cp config_x86_standard.env config.env   # or config_rpi5.env
#   - PBS_PARTITION must already exist (create and format before running):
#       parted /dev/sdX mkpart primary ext4 <start> <end>
#       mkfs.ext4 -m 0 /dev/sdXN
#   - aarch64: set PVE_HOSTNAME, PVE_IP, PVE_GATEWAY, PVE_IFACE in config.env
#
# After this script:
#   1. Run: rclone config  (see README for detailed instructions)
#   2. Save restic password to /etc/resticprofile/restic-password
#   3. Run restore-3-pve.sh
# =============================================================================

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ARCH="$(uname -m)"

# arm64 community repos (pxvirt/pipbs), fetch_gpg_key and the PBS fallback live
# in one shared file, so the nightly L2 dependency check (ci/check-arm64-deps.sh)
# tests exactly what this script installs from.
if [ ! -f "${SCRIPT_DIR}/lib/arm64-repos.sh" ]; then
    echo "ERROR: ${SCRIPT_DIR}/lib/arm64-repos.sh missing — copy/clone the whole repository, not just this script."
    exit 1
fi
# shellcheck source=lib/arm64-repos.sh
. "${SCRIPT_DIR}/lib/arm64-repos.sh"

# Read this machine's own Debian codename rather than hardcoding one —
# every apt repo line below used to pin a specific codename (bookworm on
# x86, trixie on arm64), which breaks the moment Debian moves on.
. /etc/os-release

# A freshly booted cloud-init VM runs its own background package dist-upgrade
# (visible in /var/log/apt/history.log right at boot time). If this script's
# own apt calls race ahead of that instead of waiting for it, they can hit the
# package DB mid-transaction — e.g. Ceph libs half-upgraded — and fail with
# unmet dependencies that look identical to a genuinely broken repo. Wait for
# cloud-init to fully finish first, same fix already applied to the template
# build script (the former setup-x86-template.sh) for the identical race.
#
# The wait must be bounded, though. cloud-final is ordered after multi-user.target,
# and on the golden image's first boot multi-user never completes: cloud-init renders
# "127.0.1.1 <host>" into /etc/hosts, pmxcfs refuses a loopback node address, and
# pve-firewall-commit / pve-sdn-commit wait on pve-cluster forever. Step 0 is what
# fixes /etc/hosts, so an unbounded "cloud-init status --wait" deadlocks here.
# Golden run #8 (2026-11-28) hung 3.5 h on exactly that. Stop waiting once
# cloud-config is done and cloud-final is only queued behind that boot ordering
# (the golden seed installs no packages, so there is no apt race to protect).
if command -v cloud-init &>/dev/null; then
    for _ in $(seq 1 120); do
        cloud-init status 2>/dev/null | grep -q '^status: running' || break
        if systemctl is-failed -q pve-cluster 2>/dev/null \
           && systemctl is-active -q cloud-config 2>/dev/null \
           && [ "$(systemctl show -p ActiveState --value cloud-final 2>/dev/null)" = inactive ]; then
            echo "cloud-init: cloud-final is queued behind pve-cluster (down until Step 0 fixes /etc/hosts) — continuing"
            break
        fi
        sleep 5
    done
    cloud-init status 2>/dev/null | grep -q '^status: running' \
        && echo "WARNING: cloud-init still running — continuing anyway" || true
fi

# Stop all background apt services and timers to prevent lock conflicts
systemctl stop apt-daily.timer apt-daily-upgrade.timer \
    apt-daily.service apt-daily-upgrade.service \
    unattended-upgrades 2>/dev/null || true
pkill -x apt-get 2>/dev/null || true
sleep 2
# Remove dpkg/apt lock files and fix any interrupted dpkg state.
# Only run dpkg --configure -a when PVE is already installed (pvesh present).
# On arm64 Step 0, the template may have partially installed PVE packages;
# configuring them would restart services and break the SSH session.
rm -f /var/lib/dpkg/lock /var/lib/dpkg/lock-frontend /var/cache/apt/archives/lock 2>/dev/null || true
if command -v pvesh &>/dev/null; then
    dpkg --configure -a 2>/dev/null || true
fi
# Remove potentially corrupted binary cache files (left by killed apt-daily)
rm -f /var/cache/apt/pkgcache.bin /var/cache/apt/srcpkgcache.bin

# ---------------------------------------------------------------------------
# _arm64_check_compat — deep pxvirt/pipbs compatibility check
#
# Inspects package metadata to verify that the proxmox-backup-client
# provided by pipbs satisfies the version constraint declared by
# libpve-storage-perl (the module that defines PVE's backup API).
# Falls back to major.minor comparison if metadata is unavailable.
#
# Both repos must be added and apt updated before calling this.
#
# Sets (exported):
#   PVE_INSTALL_VERSION  — if pxvirt must be pinned to an older version
#   PIPBS_PINNED_VERSION — if pipbs must be pinned to an older version
# ---------------------------------------------------------------------------
_arm64_check_compat() {
    local pve_cand pbs_cand pbc_cand pbc_min

    pve_cand="$(apt-cache policy proxmox-ve 2>/dev/null | awk '/Candidate:/{print $2}')"
    pbs_cand="$(apt-cache policy proxmox-backup-server 2>/dev/null | awk '/Candidate:/{print $2}')"
    pbc_cand="$(apt-cache policy proxmox-backup-client 2>/dev/null | awk '/Candidate:/{print $2}')"

    [ -z "${pve_cand}" ] && { echo "  WARNING: proxmox-ve not found in pxvirt repo"; return; }
    [ -z "${pbs_cand}" ] && { echo "  WARNING: proxmox-backup-server not found in pipbs repo"; return; }

    echo "  pxvirt  proxmox-ve:            ${pve_cand}"
    echo "  pipbs   proxmox-backup-server: ${pbs_cand}"
    echo "  pipbs   proxmox-backup-client: ${pbc_cand:-not found}"

    # Find the minimum proxmox-backup-client version required by this PVE build.
    # PVE declares this via libpve-storage-perl (the backup API module).
    # Note: grep returning 1 (no match) must not kill the script under set -euo pipefail.
    pbc_min="$(apt-cache show proxmox-ve 2>/dev/null \
        | grep "^Depends:" | tr ',' '\n' \
        | grep 'proxmox-backup-client' \
        | grep -oE '>= [^ )]+' | awk '{print $2}' | head -1 || true)"
    if [ -z "${pbc_min}" ]; then
        pbc_min="$(apt-cache show libpve-storage-perl 2>/dev/null \
            | grep "^Depends:" | tr ',' '\n' \
            | grep 'proxmox-backup-client' \
            | grep -oE '>= [^ )]+' | awk '{print $2}' | head -1 || true)"
    fi

    if [ -n "${pbc_min}" ] && [ -n "${pbc_cand}" ]; then
        echo "  API requirement: proxmox-backup-client >= ${pbc_min}"
        if dpkg --compare-versions "${pbc_cand}" ge "${pbc_min}"; then
            echo "  API check OK: ${pbc_cand} satisfies >= ${pbc_min}"
            return
        fi
        echo ""
        echo "WARNING: API incompatibility detected!"
        echo "  proxmox-ve ${pve_cand} requires proxmox-backup-client >= ${pbc_min}"
        echo "  pipbs provides proxmox-backup-client ${pbc_cand} — does not satisfy"
    else
        # No metadata available — fall back to major.minor string comparison
        local pve_mm pbs_mm
        pve_mm="$(echo "${pve_cand}" | sed 's/^[0-9]*://' | cut -d. -f1,2)"
        pbs_mm="$(echo "${pbs_cand}" | sed 's/^[0-9]*://' | cut -d. -f1,2)"
        echo "  No backup-client API metadata found — falling back to major.minor"
        echo "  pxvirt major.minor: ${pve_mm}   pipbs major.minor: ${pbs_mm}"
        if [ "${pve_mm}" = "${pbs_mm}" ]; then
            echo "  Version check OK (major.minor match)"
            return
        fi
        echo ""
        echo "WARNING: major.minor mismatch: proxmox-ve ${pve_mm} vs proxmox-backup-server ${pbs_mm}"
    fi

    # Incompatible — try pinning pxvirt to an older version that pipbs can satisfy
    echo "  Searching for a compatible pxvirt version..."
    local candidate_pve req
    while IFS= read -r candidate_pve; do
        [ "${candidate_pve}" = "${pve_cand}" ] && continue
        if [ -n "${pbc_min}" ]; then
            req="$(apt-cache show "proxmox-ve=${candidate_pve}" 2>/dev/null \
                | grep "^Depends:" | tr ',' '\n' \
                | grep 'proxmox-backup-client' \
                | grep -oE '>= [^ )]+' | awk '{print $2}' | head -1 || true)"
            # If this older PVE has no direct dep, check libpve-storage-perl of same version
            [ -z "${req}" ] && req="$(apt-cache show "libpve-storage-perl" 2>/dev/null \
                | grep "^Depends:" | tr ',' '\n' \
                | grep 'proxmox-backup-client' \
                | grep -oE '>= [^ )]+' | awk '{print $2}' | head -1 || true)"
            if [ -n "${req}" ] && [ -n "${pbc_cand}" ] \
                && dpkg --compare-versions "${pbc_cand}" ge "${req}"; then
                echo "  Found compatible pxvirt: ${candidate_pve} (needs backup-client >= ${req}, pipbs has ${pbc_cand})"
                PVE_INSTALL_VERSION="${candidate_pve}"
                return
            fi
        else
            # major.minor fallback
            local mm pbs_mm2
            mm="$(echo "${candidate_pve}" | sed 's/^[0-9]*://' | cut -d. -f1,2)"
            pbs_mm2="$(echo "${pbs_cand}" | sed 's/^[0-9]*://' | cut -d. -f1,2)"
            if [ "${mm}" = "${pbs_mm2}" ]; then
                echo "  Found compatible pxvirt: ${candidate_pve} (major.minor match)"
                PVE_INSTALL_VERSION="${candidate_pve}"
                return
            fi
        fi
    done < <(apt-cache madison proxmox-ve 2>/dev/null \
        | awk -F'|' '{gsub(/ /,"",$2); print $2}' | sort -rV)

    # PVE pinning failed — try finding an older pipbs version instead
    # proxmox-backup-client and proxmox-backup-server share the same version number
    echo "  No compatible pxvirt version found. Searching for compatible pipbs version..."
    local candidate_pbs
    while IFS= read -r candidate_pbs; do
        [ "${candidate_pbs}" = "${pbs_cand}" ] && continue
        if [ -n "${pbc_min}" ]; then
            if dpkg --compare-versions "${candidate_pbs}" ge "${pbc_min}"; then
                echo "  Found compatible pipbs: ${candidate_pbs} (backup-client >= ${pbc_min})"
                export PIPBS_PINNED_VERSION="${candidate_pbs}"
                return
            fi
        else
            local pbs_mm_c pve_mm2
            pbs_mm_c="$(echo "${candidate_pbs}" | sed 's/^[0-9]*://' | cut -d. -f1,2)"
            pve_mm2="$(echo "${pve_cand}" | sed 's/^[0-9]*://' | cut -d. -f1,2)"
            if [ "${pbs_mm_c}" = "${pve_mm2}" ]; then
                echo "  Found compatible pipbs: ${candidate_pbs} (major.minor match)"
                export PIPBS_PINNED_VERSION="${candidate_pbs}"
                return
            fi
        fi
    done < <(apt-cache madison proxmox-backup-server 2>/dev/null \
        | awk -F'|' '{gsub(/ /,"",$2); print $2}' | sort -rV)

    echo ""
    echo "WARNING: Could not find a compatible version pair automatically."
    echo "  Proceeding with latest of both — check compatibility manually:"
    echo "    pxvirt: https://us.mirrors.lierfang.com/pxcloud/pxvirt"
    echo "    pipbs:  https://github.com/dexogen/pipbs"
    echo ""
}

# fetch_gpg_key: see lib/arm64-repos.sh

# Helper: kill any background apt and wait for lists lock before running apt-get
apt_get() {
    # Stop apt-daily timers/services — they restart after reboot and can corrupt
    # /var/cache/apt/ mid-run, causing "rename srcpkgcache.bin.teeXXXX ENOENT".
    systemctl stop apt-daily.timer apt-daily-upgrade.timer \
        apt-daily.service apt-daily-upgrade.service 2>/dev/null || true
    pkill -x apt-get 2>/dev/null || true
    # Ensure cache directory exists and stale binary caches are gone.
    mkdir -p /var/cache/apt
    rm -f /var/cache/apt/pkgcache.bin /var/cache/apt/srcpkgcache.bin
    for _i in $(seq 1 12); do
        flock -n /var/lib/apt/lists/lock true 2>/dev/null && break
        echo "  apt lists lock busy ($_i/12), waiting 5s..."
        sleep 5
    done
    apt-get -o DPkg::Lock::Timeout=300 "$@"
}

# Load configuration
if [ ! -f "${SCRIPT_DIR}/config.env" ]; then
    echo "ERROR: config.env not found in ${SCRIPT_DIR}"
    echo "Copy config_home.env or config_cabin.env to config.env and edit it first!"
    exit 1
fi
source "${SCRIPT_DIR}/config.env"

# =============================================================================
# Step 0 (aarch64 only): Install Proxmox VE if not already present, and make
# this node the configured one (hostname, /etc/hosts, vmbr0, cloud-init off).
#
# Two starting points need Step 0:
#   * plain Raspberry Pi OS — PVE missing: install it AND configure the node
#   * the golden image (ci/build-golden-image.sh) — PVE, PBS and the tools are
#     preinstalled but the image is generic: no hostname/IP/bridge for THIS
#     node yet. Configure the node, skip the package install.
# A node already configured as config.env describes skips Step 0 entirely, so
# re-running this script on a working host never rewrites its network.
# =============================================================================
_node_configured() {
    local ip_addr="${PVE_IP%%/*}"
    [ "$(hostname)" = "${PVE_HOSTNAME:-}" ] || return 1
    grep -qE '^\s*iface\s+vmbr0\s+inet\s+static' /etc/network/interfaces 2>/dev/null || return 1
    grep -qE "^\s*address\s+${ip_addr//./\\.}(/|\s|$)" /etc/network/interfaces 2>/dev/null || return 1
    grep -qE "^${ip_addr//./\\.}\s.*\b${PVE_HOSTNAME}\b" /etc/hosts || return 1
    # cloud-init must be off (or absent), or it rewrites /etc/hosts on the next boot
    ! command -v cloud-init &>/dev/null || [ -e /etc/cloud/cloud-init.disabled ] || return 1
}
PVE_PREINSTALLED=0
command -v pvesh &>/dev/null && PVE_PREINSTALLED=1
if [ "${ARCH}" = "aarch64" ] && { [ "${PVE_PREINSTALLED}" -eq 0 ] || ! _node_configured; }; then
    # Where PVE comes from on arm64:
    #   pxvirt   — community PVE arm64 port (what the cabin Pi runs today; default)
    #   official — Proxmox's own arm64 build (PVE 9.2+). PBS stays pipbs either
    #              way: there is no official PBS arm64 build.
    PVE_ARM64_SOURCE="${PVE_ARM64_SOURCE:-pxvirt}"
    case "${PVE_ARM64_SOURCE}" in
        pxvirt|official) ;;
        *) echo "ERROR: PVE_ARM64_SOURCE must be 'pxvirt' or 'official' (got '${PVE_ARM64_SOURCE}')"; exit 1 ;;
    esac
    if [ "${PVE_PREINSTALLED}" -eq 1 ]; then
        echo "=== Step 0: Configure this node (PVE preinstalled — golden image) ==="
        # Safety: Step 0 rewrites hostname, /etc/hosts and /etc/network/interfaces.
        # On the golden image's first boot there are no guests yet. If there ARE,
        # this is a live node whose config just doesn't match config.env — refuse
        # instead of rewriting its network.
        # Count guests WITHOUT depending on pve-cluster: on the golden image's first
        # boot pmxcfs is down (node name -> 127.0.1.1), so qm/pct fail — and under
        # pipefail a failing qm inside $(...) silently ended this script (DR #75).
        # config.db is read directly too, so a live node whose pve-cluster is down
        # is still recognised as having guests.
        _guests_api="$( { qm list 2>/dev/null || true; pct list 2>/dev/null || true; } | awk '$1 ~ /^[0-9]+$/' | wc -l)"
        _guests_db=0
        if [ -s /var/lib/pve-cluster/config.db ] && command -v sqlite3 &>/dev/null; then
            _guests_db="$(sqlite3 -readonly /var/lib/pve-cluster/config.db \
                "SELECT count(*) FROM tree WHERE name GLOB '[0-9]*.conf'" 2>/dev/null || echo 0)"
        fi
        _guests=$(( _guests_api > _guests_db ? _guests_api : _guests_db ))
        if [ "${_guests}" -gt 0 ]; then
            echo "ERROR: PVE is installed and has ${_guests} guest(s), but the node does not match config.env"
            echo "  (hostname '$(hostname)' vs '${PVE_HOSTNAME}', vmbr0/address/hosts entry for ${PVE_IP})."
            echo "  Step 0 would rewrite this node's network — refusing. Fix config.env to match the node."
            exit 1
        fi
    else
        echo "=== Step 0: Install Proxmox VE (arm64 / ${PVE_ARM64_SOURCE}) ==="
        echo "  pvesh not found — PVE not yet installed."
    fi
    echo ""

    # Validate required config vars
    for _var in PVE_HOSTNAME PVE_IP PVE_GATEWAY PVE_IFACE; do
        if [ -z "${!_var:-}" ]; then
            echo "ERROR: ${_var} is not set in config.env"
            echo "  Add PVE_HOSTNAME, PVE_IP, PVE_GATEWAY, PVE_DNS, PVE_IFACE to config.env"
            exit 1
        fi
    done
    PVE_DNS="${PVE_DNS:-8.8.8.8}"

    # Verify interface exists
    if ! ip link show "${PVE_IFACE}" &>/dev/null; then
        echo "ERROR: interface '${PVE_IFACE}' not found. Set PVE_IFACE in config.env."
        echo "Available interfaces:"
        ip -o link show | awk '{print "  " $2}' | sed 's/://'
        exit 1
    fi

    echo "  Hostname:  ${PVE_HOSTNAME}"
    echo "  IP:        ${PVE_IP}"
    echo "  Gateway:   ${PVE_GATEWAY}"
    echo "  Interface: ${PVE_IFACE}"
    echo ""
    if [ "${CI:-}" = "true" ]; then
        echo "  CI mode: skipping confirmation, continuing automatically."
    else
        if [ "${PVE_PREINSTALLED}" -eq 1 ]; then
            read -p "Press Enter to configure this node (hostname, network, reboot) or Ctrl+C to abort..."
        else
            read -p "Press Enter to install Proxmox VE or Ctrl+C to abort..."
        fi
    fi

    export DEBIAN_FRONTEND=noninteractive

    # Set hostname
    hostnamectl set-hostname "${PVE_HOSTNAME}"
    # pmxcfs (pve-cluster) needs the node name to resolve to the node's real, non-loopback
    # IP. With 127.0.1.1, /etc/pve stays empty after the reboot. Drop the 127.0.1.1 line
    # and any old entries for this name, then map it to PVE_IP.
    PVE_IP_ADDR="${PVE_IP%%/*}"
    awk -v h="${PVE_HOSTNAME}" '
        $1 == "127.0.1.1" { next }
        { for (i = 2; i <= NF; i++) if ($i == h || $i == h ".local") next }
        { print }' /etc/hosts > /etc/hosts.restore-1.tmp
    echo "${PVE_IP_ADDR} ${PVE_HOSTNAME}.local ${PVE_HOSTNAME}" >> /etc/hosts.restore-1.tmp
    cat /etc/hosts.restore-1.tmp > /etc/hosts && rm -f /etc/hosts.restore-1.tmp
    # From here on PVE owns the node's identity and network. Raspberry Pi OS runs
    # cloud-init on EVERY boot (Imager seed). With manage_etc_hosts: true it re-renders
    # /etc/hosts and wipes the entry above, so pve-cluster fails and root's
    # authorized_keys (a symlink into /etc/pve/priv) stops working (CI #307/#309).
    # A cloud.cfg.d drop-in is not enough: the seed's user-data overrides it. cloud-init
    # already did its only job (user + SSH key on first boot), so switch it off entirely.
    if command -v cloud-init &>/dev/null; then
        touch /etc/cloud/cloud-init.disabled
        echo "  cloud-init disabled (PVE now owns hostname, /etc/hosts and network)"
    fi

    # Set root password (required for headless DR access via SSH or console)
    if [ -n "${ROOT_PASSWORD:-}" ]; then
        echo "root:${ROOT_PASSWORD}" | chpasswd
        echo "  Root password set."
    else
        echo "  WARNING: ROOT_PASSWORD not set in config.env — root login via password disabled."
    fi

    # Enable SSH password authentication
    sed -i 's/^#*PasswordAuthentication.*/PasswordAuthentication yes/' /etc/ssh/sshd_config
    sed -i 's/^#*PermitRootLogin.*/PermitRootLogin yes/' /etc/ssh/sshd_config
    grep -q "^PasswordAuthentication" /etc/ssh/sshd_config || echo "PasswordAuthentication yes" >> /etc/ssh/sshd_config
    grep -q "^PermitRootLogin" /etc/ssh/sshd_config || echo "PermitRootLogin yes" >> /etc/ssh/sshd_config

    # Disable cloud-init network management (common on Pi images)
    if [ -d /etc/cloud ]; then
        echo "network: {config: disabled}" > /etc/cloud/cloud.cfg.d/99-disable-network-config.cfg
    fi

    # Update package lists and upgrade OS before installing anything
    apt_get update
    apt_get dist-upgrade -y

    # Configure vmbr0 bridge
    apt_get install -y ifupdown2 gpg curl
    cat > /etc/network/interfaces << EOF
auto lo
iface lo inet loopback

iface ${PVE_IFACE} inet manual

auto vmbr0
iface vmbr0 inet static
    address ${PVE_IP}
    gateway ${PVE_GATEWAY}
    dns-nameservers ${PVE_DNS}
    bridge-ports ${PVE_IFACE}
    bridge-stp off
    bridge-fd 0
EOF

    # --- Package install: only when PVE is not there yet (not on the golden image) ---
    if [ "${PVE_PREINSTALLED}" -eq 0 ]; then
    apt_get install -y ca-certificates curl gnupg
    PVE_INSTALL_VERSION=""
    if [ "${PVE_ARM64_SOURCE}" = "official" ]; then
        # Official Proxmox arm64 repo — see lib/arm64-repos.sh. Package set per
        # the official "Install Proxmox VE on Debian 13 Trixie" wiki, WITHOUT its
        # "install proxmox-default-kernel + reboot" step: a Pi must keep booting
        # its own rpi kernel. proxmox-ve still pulls in proxmox-default-kernel as
        # a dependency, but it is never booted — Pi OS's z50-raspi-firmware
        # kernel/initramfs hooks only copy *-rpi-* kernels to /boot/firmware
        # (anything else: "Unsupported kernel version - skipping setup").
        add_official_pve_repo "${VERSION_CODENAME}"
        apt_get update
        PVE_PKGS=(proxmox-ve postfix open-iscsi chrony)
    else
        # pxvirt (community PVE ARM64 port) — see lib/arm64-repos.sh
        add_pxvirt_repo "${VERSION_CODENAME}"

        # Temporarily add pipbs repo so we can compare versions before installing anything
        add_pipbs_repo "${VERSION_CODENAME}"
        apt_get update

        # Check pxvirt vs pipbs API compatibility BEFORE installing either
        echo "  Checking pxvirt/pipbs compatibility via package metadata..."
        _arm64_check_compat

        # Remove pipbs repo — Step 1 will re-add it properly after reboot
        rm -f /etc/apt/sources.list.d/pipbs.list
        apt_get update -qq
        PVE_PKGS=(proxmox-ve pve-qemu-kvm)
    fi

    for _attempt in 1 2 3; do
        if [ -n "${PVE_INSTALL_VERSION}" ]; then
            apt_get install -y "proxmox-ve=${PVE_INSTALL_VERSION}" "${PVE_PKGS[@]:1}" && break
        else
            apt_get install -y "${PVE_PKGS[@]}" && break
        fi
        echo "  ${PVE_ARM64_SOURCE} PVE install attempt ${_attempt}/3 failed, retrying in 15s..."
        sleep 15
        rm -f /var/lib/dpkg/lock /var/lib/dpkg/lock-frontend /var/cache/apt/archives/lock 2>/dev/null || true
        dpkg --configure -a 2>/dev/null || true
        apt_get update -qq
    done
    command -v pvesh &>/dev/null || { echo "ERROR: proxmox-ve install failed after 3 attempts"; exit 1; }

    if [ "${PVE_ARM64_SOURCE}" = "pxvirt" ]; then
        # The proxmox-ve package's own postinst re-registers its documented default
        # apt source (bare mirrors.lierfang.com, codename bookworm) regardless of
        # what we configured above. Force every lierfang.com source back onto the
        # working mirror + real codename (see lib/arm64-repos.sh).
        echo "  Fixing proxmox-ve's auto-added pxvirt repo entry (wrong mirror/codename)..."
        fix_pxvirt_sources "${VERSION_CODENAME}"
    fi
    fi  # --- end of package install ---

    # Remove enterprise repos (require a subscription, apt update fails with 401):
    # by filename, and any source file pointing at enterprise.proxmox.com (PVE 9
    # also ships deb822 *.sources files, e.g. for Ceph).
    rm -f /etc/apt/sources.list.d/*enterprise*
    for _f in $(grep -l "enterprise\.proxmox\.com" /etc/apt/sources.list.d/* 2>/dev/null || true); do
        echo "  Removing enterprise repo source ${_f}"
        rm -f "${_f}"
    done
    apt_get update -qq

    # Switch to 4k page-size kernel — required for PBS on Pi5
    if [ "$(getconf PAGE_SIZE)" != "4096" ]; then
        if grep -q "^kernel=" /boot/firmware/config.txt 2>/dev/null; then
            sed -i 's/^kernel=.*/kernel=kernel8.img/' /boot/firmware/config.txt
        else
            echo "kernel=kernel8.img" >> /boot/firmware/config.txt
        fi
        echo "  4k kernel configured (kernel=kernel8.img)"
    fi

    # Disable cloud-init network management
    if [ -d /etc/cloud ]; then
        echo "network: {config: disabled}" > /etc/cloud/cloud.cfg.d/99-disable-network-config.cfg
    fi

    # Remove cloud-init's systemd-networkd config files — they conflict with
    # ifupdown2's bridge setup (both try to manage eth0 after reboot).
    rm -f /etc/systemd/network/10-cloud-init-*.network 2>/dev/null || true
    rm -f /run/systemd/network/10-cloud-init-*.network 2>/dev/null || true

    # Mask systemd-networkd so it does not restart and recreate configs.
    # ifupdown2 (installed by pxvirt) takes sole control of networking.
    # resolvconf (also installed by pxvirt) feeds DNS from dns-nameservers
    # in /etc/network/interfaces — do NOT write a static resolv.conf here.
    systemctl disable systemd-networkd systemd-networkd-wait-online 2>/dev/null || true
    systemctl mask systemd-networkd 2>/dev/null || true

    PVE_IP_ADDR="${PVE_IP%/*}"
    echo ""
    if [ "${PVE_PREINSTALLED}" -eq 1 ]; then
        echo "=== Node configured (${PVE_HOSTNAME}, ${PVE_IP} on vmbr0). Rebooting in 5 seconds... ==="
    else
        echo "=== Proxmox VE installed. Rebooting in 5 seconds... ==="
    fi
    echo "After reboot, run this script again: ./restore-1-install.sh"
    echo "Proxmox GUI will be at: https://${PVE_IP_ADDR}:8006"
    sleep 5
    reboot
    exit 0
fi

# On aarch64 after PVE reboot, resolvconf (installed by pxvirt) may have
# recreated /etc/resolv.conf as a symlink, overwriting the static file
# written in Step 0. Check and fix DNS before anything else.
if [ "${ARCH}" = "aarch64" ]; then
    if ! getent hosts deb.debian.org &>/dev/null 2>&1; then
        echo "  DNS not working after reboot — fixing /etc/resolv.conf..."
        rm -f /etc/resolv.conf
        printf "nameserver %s\nnameserver 1.1.1.1\n" "${PVE_DNS:-8.8.8.8}" > /etc/resolv.conf
        echo "  resolv.conf: $(cat /etc/resolv.conf)"
    fi
fi

echo "=== Configuration loaded ==="
echo "  Architecture:     ${ARCH}"
echo "  PBS partition:    ${PBS_PARTITION}"
echo "  PBS datastore:    ${PBS_DATASTORE_PATH}"
echo "  PBS retention:    ${PBS_RETENTION_LOCAL}"
echo "  Google Drive:     ${RESTICPROFILE_GDRIVE_REMOTE}:${RESTICPROFILE_GDRIVE_PATH}"
echo ""

# -----------------------------------------------------------------------------
# Sanity check: PBS partition must be a dedicated block device
# -----------------------------------------------------------------------------
echo "=== Sanity check: PBS partition ==="

# Check partition exists as block device
if [ ! -b "${PBS_PARTITION}" ]; then
    echo "ERROR: ${PBS_PARTITION} is not a block device or does not exist."
    echo "  Create and format the partition first:"
    echo "    parted /dev/sdX mkpart primary ext4 <start> <end>"
    echo "    mkfs.ext4 -m 0 ${PBS_PARTITION}"
    exit 1
fi

# Must be a real disk or partition — never a loop/zram/optical device. Raspberry
# Pi OS puts its swap on a loop device (rpi-swap), and zram is "disk"-like.
PBS_DEV_TYPE="$(lsblk -dno TYPE "${PBS_PARTITION}" 2>/dev/null | head -1)"
case "${PBS_DEV_TYPE}" in
    # lvm: the home x86 node keeps PBS on an LV in its thin pool (pve/pbs-datastore)
    disk|part|lvm|crypt) ;;
    *) echo "ERROR: ${PBS_PARTITION} is a '${PBS_DEV_TYPE:-unknown}' device, not a disk, partition or LV."; exit 1 ;;
esac
case "$(basename "${PBS_PARTITION}")" in
    zram*|loop*|sr*) echo "ERROR: ${PBS_PARTITION} is a zram/loop/optical device — refusing to use it for PBS."; exit 1 ;;
esac
# ...and never anything currently in use as swap
if awk 'NR>1 {print $1}' /proc/swaps | grep -qx "$(readlink -f "${PBS_PARTITION}")"; then
    echo "ERROR: ${PBS_PARTITION} is an active swap device — refusing to use it for PBS."
    exit 1
fi

# Check that PBS_PARTITION is not the root partition
# Compare canonical paths: an LV has several names (/dev/pve/x, /dev/mapper/pve-x, /dev/dm-N)
PBS_DEV_REAL="$(readlink -f "${PBS_PARTITION}")"
ROOT_DEV="$(df / | awk 'NR==2 {print $1}')"
if [ "${PBS_DEV_REAL}" = "$(readlink -f "${ROOT_DEV}")" ]; then
    echo "ERROR: ${PBS_PARTITION} is the root partition!"
    echo "  PBS must be on a dedicated partition, not the OS partition."
    exit 1
fi

# Check PBS_DATASTORE_PATH is not already mounted by something else
if mount | grep -q " on ${PBS_DATASTORE_PATH} "; then
    MOUNTED_DEV="$(mount | grep " on ${PBS_DATASTORE_PATH} " | awk '{print $1}')"
    if [ "$(readlink -f "${MOUNTED_DEV}")" != "${PBS_DEV_REAL}" ]; then
        echo "ERROR: ${PBS_DATASTORE_PATH} is already mounted by ${MOUNTED_DEV}, not ${PBS_PARTITION}."
        echo "  Unmount it first or change PBS_DATASTORE_PATH in config.env"
        exit 1
    fi
fi

# Check PBS partition size is at least 15% of total disk
PBS_SIZE_BYTES="$(lsblk -bno SIZE "${PBS_PARTITION}" 2>/dev/null | head -1)"
PBS_SIZE_GB=$(( PBS_SIZE_BYTES / 1024 / 1024 / 1024 ))
# Physical disk underneath: walk the dependency tree (partition → disk, LV → thin pool →
# PV partition → disk, LUKS → partition → disk) and take the first TYPE=disk entry.
PBS_DISK="$(lsblk -snlo NAME,TYPE "${PBS_DEV_REAL}" 2>/dev/null | awk '$2=="disk"{print $1; exit}')"
[ -z "${PBS_DISK}" ] && PBS_DISK="$(basename "${PBS_DEV_REAL}")"
DISK_SIZE_BYTES="$(lsblk -bno SIZE "/dev/${PBS_DISK}" 2>/dev/null | head -1)"
DISK_SIZE_GB=$(( DISK_SIZE_BYTES / 1024 / 1024 / 1024 ))
REQUIRED_GB=$(( DISK_SIZE_GB * 15 / 100 ))

echo "  PBS partition:    ${PBS_PARTITION} (${PBS_SIZE_GB} GB)"
echo "  Total disk:       /dev/${PBS_DISK} (${DISK_SIZE_GB} GB)"
echo "  Minimum required: ${REQUIRED_GB} GB (15% of disk)"

if [ "${PBS_SIZE_GB}" -lt "${REQUIRED_GB}" ]; then
    echo ""
    echo "WARNING: PBS partition (${PBS_SIZE_GB} GB) is smaller than 15% of total disk (${REQUIRED_GB} GB)."
    echo "  This may be too small for multiple backup snapshots."
    if [ "${CI:-}" = "true" ]; then
        echo "  CI mode: skipping size warning prompt, continuing automatically."
    else
        read -p "Continue anyway? (y/N) " confirm
        if [ "${confirm}" != "y" ] && [ "${confirm}" != "Y" ]; then
            echo "Aborted."
            exit 1
        fi
    fi
else
    echo "  Size check:       OK (${PBS_SIZE_GB} GB >= ${REQUIRED_GB} GB minimum)"
fi

echo ""
if [ "${CI:-}" = "true" ]; then
    echo "CI mode: skipping confirmation prompt, continuing automatically."
else
    read -p "Does this look correct? Press Enter to continue or Ctrl+C to abort..."
fi

# -----------------------------------------------------------------------------
# ARM64 (Raspberry Pi): check 4k page-size — required for PBS
# -----------------------------------------------------------------------------
if [ "${ARCH}" = "aarch64" ]; then
    PAGE_SIZE="$(getconf PAGE_SIZE)"
    if [ "${PAGE_SIZE}" != "4096" ]; then
        echo ""
        echo "=== WARNING: ARM64 wrong kernel page-size detected! ==="
        echo "  Current page size: ${PAGE_SIZE} (need 4096)"
        echo "  PBS requires a 4k page-size kernel."
        echo "  Raspberry Pi 5 ships with a 16k kernel by default."
        echo ""
        read -p "Add kernel=kernel8.img to /boot/firmware/config.txt and reboot? (y/N) " confirm
        if [ "${confirm}" = "y" ] || [ "${confirm}" = "Y" ]; then
            echo "kernel=kernel8.img" >> /boot/firmware/config.txt
            echo "Rebooting in 5 seconds... Run this script again after reboot."
            sleep 5
            reboot
        else
            echo "Aborting. Fix page-size manually and re-run."
            exit 1
        fi
    fi
    echo "  Page size: ${PAGE_SIZE} OK"
fi

echo "=== Step 1: Install Proxmox Backup Server ==="
echo "  Host OS codename: ${VERSION_CODENAME}"
if [ "${ARCH}" = "aarch64" ]; then
    echo "  ARM64 detected — using community pipbs repository..."
    apt_get install -y ca-certificates curl gnupg unzip
    add_pipbs_repo "${VERSION_CODENAME}"
else
    echo "  x86_64 detected — using official Proxmox repository..."
    echo "deb http://download.proxmox.com/debian/pbs ${VERSION_CODENAME} pbs-no-subscription" \
        > /etc/apt/sources.list.d/pbs.list
fi
apt_get update
# Bring the base image's already-installed packages (e.g. librados2) in line with
# the current repo index before installing PBS — otherwise a freshly built image
# can hit unmet dependencies when upstream has moved past what the image shipped with.
# Must be dist-upgrade: plain 'upgrade' refuses any change that requires adding/
# removing packages, so it silently leaves interdependent clusters (e.g. the Ceph
# libs proxmox-backup-server depends on) held back instead of resolving them.
apt_get dist-upgrade -y

# ARM64 only: check compatibility BEFORE installing pipbs.
# If Step 0 already ran _arm64_check_compat and set PIPBS_PINNED_VERSION, use it.
# Otherwise (second run after reboot, env var lost) run the check fresh here.
PBS_INSTALL_VERSION="${PIPBS_PINNED_VERSION:-}"
if [ "${ARCH}" = "aarch64" ] && [ -z "${PBS_INSTALL_VERSION}" ]; then
    echo "  Checking pxvirt/pipbs compatibility via package metadata..."
    _arm64_check_compat
    PBS_INSTALL_VERSION="${PIPBS_PINNED_VERSION:-}"
fi

# ARM64 only: the API check above says nothing about whether apt can co-install
# pipbs's PBS next to pxvirt's PVE. 2026-11-19: pipbs 4.2.11-1 declares
# "Breaks: proxmox-mail-forward (<< 1.1.0)" but pxvirt only ships 1.0.2 (which
# pve-manager depends on), so apt resolves it only by REMOVING proxmox-ve +
# pve-manager and pve-apt-hook aborts. pipbs keeps no old versions in its index.
# Order of attempts:
#   1. latest (or API-pinned) pipbs version
#   2. any older pipbs version still in the index
#   3. self-hosted known-good debs (PBS_ARM64_FALLBACK_*): the exact PBS version
#      the cabin Pi 5 runs, kept as a GitHub release so a full disaster rebuild
#      works even when pipbs and pxvirt are out of step.
# Every attempt is dry-run first; the fallback is only used while 1+2 fail, so
# installs go back to the latest pipbs automatically once pxvirt catches up.
# PBS_ARM64_FALLBACK_{VERSION,SINCE,URL,DEBS}: see lib/arm64-repos.sh
PBS_ARM64_FALLBACK_MARKER="/root/.pbs-arm64-fallback"

_pbs_install_ok() {
    # $@ = apt install args (package spec(s) and/or ./local.deb paths)
    # OK = dry-run resolves (exit 0 — an unresolvable older pin prints no Remv
    # lines, so exit status matters too) AND removes no PVE package.
    local sim
    sim="$(apt-get -s install "$@" 2>/dev/null)" || return 1
    ! printf '%s\n' "${sim}" \
        | grep -qE '^Remv (proxmox-ve|pve-manager|qemu-server|pve-container|pve-cluster) '
}

# Download + sha256-verify the self-hosted fallback debs into $1. Returns 1 on any failure.
_pbs_fetch_fallback_debs() {
    local dir="$1" sum file
    mkdir -p "${dir}"
    while read -r sum file; do
        [ -z "${file}" ] && continue
        curl -fsSL --retry 3 -o "${dir}/${file}" "${PBS_ARM64_FALLBACK_URL}/${file}" || return 1
        echo "${sum}  ${dir}/${file}" | sha256sum -c --quiet - || return 1
    done <<< "${PBS_ARM64_FALLBACK_DEBS}"
}

PBS_INSTALL_DEBS=()
rm -f "${PBS_ARM64_FALLBACK_MARKER}"
if [ "${ARCH}" = "aarch64" ]; then
    _spec="proxmox-backup-server${PBS_INSTALL_VERSION:+=${PBS_INSTALL_VERSION}}"
    if ! _pbs_install_ok "${_spec}"; then
        echo "  WARNING: installing ${_spec} would remove PVE packages (or does not resolve) — searching older pipbs versions..."
        _found=""
        while IFS= read -r _v; do
            [ -n "${PBS_INSTALL_VERSION}" ] && dpkg --compare-versions "${_v}" ge "${PBS_INSTALL_VERSION}" && continue
            if _pbs_install_ok "proxmox-backup-server=${_v}"; then
                _found="${_v}"
                break
            fi
            echo "    ${_v}: would also remove PVE packages (or does not resolve)"
        done < <(apt-cache madison proxmox-backup-server 2>/dev/null \
            | awk -F'|' '{gsub(/ /,"",$2); print $2}' | sort -rV)
        if [ -n "${_found}" ]; then
            echo "  Using pipbs proxmox-backup-server=${_found} (installs alongside current PVE)"
            PBS_INSTALL_VERSION="${_found}"
        else
            echo "  No pipbs version installs alongside current PVE — trying self-hosted fallback ${PBS_ARM64_FALLBACK_VERSION}..."
            _fb_dir="/root/pbs-arm64-fallback-${PBS_ARM64_FALLBACK_VERSION}"
            if _pbs_fetch_fallback_debs "${_fb_dir}"; then
                while read -r _sum _file; do
                    [ -n "${_file}" ] && PBS_INSTALL_DEBS+=("${_fb_dir}/${_file}")
                done <<< "${PBS_ARM64_FALLBACK_DEBS}"
            fi
            if [ "${#PBS_INSTALL_DEBS[@]}" -eq 0 ] || ! _pbs_install_ok "${PBS_INSTALL_DEBS[@]}"; then
                echo "ERROR: neither pipbs nor the self-hosted fallback (${PBS_ARM64_FALLBACK_URL})"
                echo "  installs proxmox-backup-server without removing proxmox-ve."
                echo "  pxvirt and pipbs are out of step — check both repos before retrying:"
                echo "    pxvirt: https://us.mirrors.lierfang.com/pxcloud/pxvirt"
                echo "    pipbs:  https://github.com/dexogen/pipbs"
                exit 1
            fi
            echo "  !! PBS_ARM64_FALLBACK: installing self-hosted proxmox-backup-server ${PBS_ARM64_FALLBACK_VERSION}"
            echo "  !! (latest pipbs can't co-install with pxvirt's PVE). It will be held (apt-mark hold)"
            echo "  !! so a later dist-upgrade can't try to replace it; unhold once pxvirt catches up:"
            echo "  !!   apt-mark unhold proxmox-backup-server proxmox-backup-docs"
            printf 'version=%s\nsince=%s\n' "${PBS_ARM64_FALLBACK_VERSION}" "${PBS_ARM64_FALLBACK_SINCE}" \
                > "${PBS_ARM64_FALLBACK_MARKER}"
        fi
    fi
fi

if [ "${#PBS_INSTALL_DEBS[@]}" -gt 0 ]; then
    apt_get install -y "${PBS_INSTALL_DEBS[@]}"
    apt-mark hold proxmox-backup-server proxmox-backup-docs
elif [ -n "${PBS_INSTALL_VERSION}" ]; then
    apt_get install -y "proxmox-backup-server=${PBS_INSTALL_VERSION}"
else
    apt_get install -y proxmox-backup-server
fi

# Remove enterprise repos that PBS installer adds automatically (require subscription, cause 401)
rm -f /etc/apt/sources.list.d/*enterprise*
apt_get update -qq

# ARM64 only: confirm installed versions match.
# NOTE: packages are NOT held — security updates must be able to install.
# Before running 'apt upgrade', always check that both pxvirt and pipbs
# have released matching versions first. See README.md for upgrade guidance.
if [ "${ARCH}" = "aarch64" ]; then
    PVE_VER="$(dpkg-query -W -f='${Version}' proxmox-ve 2>/dev/null | cut -d. -f1,2)"
    PBS_VER="$(dpkg-query -W -f='${Version}' proxmox-backup-server 2>/dev/null | cut -d. -f1,2)"
    echo "  Installed: proxmox-ve=${PVE_VER}  proxmox-backup-server=${PBS_VER}"
    if [ "${PVE_VER}" != "${PBS_VER}" ]; then
        echo "  WARNING: installed versions still differ — check compatibility manually."
    else
        echo "  Version check OK."
    fi
    echo "  IMPORTANT: Before upgrading, verify both pxvirt and pipbs are at the same"
    echo "  major.minor version. See README.md — 'Keeping pxvirt and pipbs in sync'."
fi

echo "=== Step 2: Install rclone ==="
# rclone's install.sh exits 3 when the latest version is already installed
# (golden image, or simply re-running this script). Under pipefail that ended
# restore-1 here (DR #76). Accept exactly 3; any other failure still stops.
_rc=0
curl -fsSL --retry 3 https://rclone.org/install.sh | bash || _rc=$?
if [ "${_rc}" -ne 0 ] && [ "${_rc}" -ne 3 ]; then
    echo "ERROR: rclone install failed (exit ${_rc})"; exit 1
fi
rclone version | awk 'NR==1'

echo "=== Step 3: Install restic ==="
apt_get install -y restic

echo "=== Step 4: Install resticprofile ==="
curl -sfL https://raw.githubusercontent.com/creativeprojects/resticprofile/master/install.sh | sh
mv bin/resticprofile /usr/local/bin/
resticprofile version

echo "=== Step 5: Mount PBS partition ==="
mkdir -p ${PBS_DATASTORE_PATH}

PBS_UUID="$(blkid -s UUID -o value ${PBS_PARTITION} || true)"
# An empty UUID would make the grep below match every line and silently skip
# the fstab entry (then: "mount: /mnt/pbs: can't find in /etc/fstab").
if [ -z "${PBS_UUID}" ]; then
    echo "ERROR: ${PBS_PARTITION} has no filesystem UUID — is it formatted (mkfs.ext4 -m 0 ${PBS_PARTITION})?"
    exit 1
fi
if ! grep -q "UUID=${PBS_UUID}" /etc/fstab; then
    echo "UUID=${PBS_UUID} ${PBS_DATASTORE_PATH} ext4 defaults,noatime 0 0" >> /etc/fstab
    echo "  Added to /etc/fstab: UUID=${PBS_UUID} -> ${PBS_DATASTORE_PATH}"
fi

systemctl daemon-reload

if ! mount | grep -q " on ${PBS_DATASTORE_PATH} "; then
    mount ${PBS_DATASTORE_PATH}
fi
echo "  Mounted ${PBS_PARTITION} at ${PBS_DATASTORE_PATH}"
df -h ${PBS_DATASTORE_PATH}

# Ensure PBS daemon is running before datastore/user operations
systemctl start proxmox-backup proxmox-backup-proxy 2>/dev/null || true
sleep 5

echo "=== Step 6: Create PBS datastore ==="
proxmox-backup-manager datastore create ${PBS_DATASTORE_NAME} ${PBS_DATASTORE_PATH}

echo "=== Step 7: Create PBS user and ACL ==="
proxmox-backup-manager user create ${PBS_USER} --password "${PBS_USER_PASSWORD}"
proxmox-backup-manager user generate-token ${PBS_USER} ${PBS_TOKEN_NAME}
proxmox-backup-manager acl update /datastore/${PBS_DATASTORE_NAME} DatastoreAdmin \
    --auth-id ${PBS_USER}

echo "=== Step 8: Create stop-proxmox-backup.sh ==="
cat > /usr/local/bin/stop-proxmox-backup.sh << 'EOF'
#!/bin/bash
echo "Waiting for PBS to finish any running tasks..."
for i in $(seq 1 60); do
    if ! proxmox-backup-manager task list --limit 100 2>/dev/null | grep -q "running"; then
        echo "PBS is idle, stopping..."
        systemctl stop proxmox-backup
        systemctl stop proxmox-backup-proxy
        echo "PBS stopped"
        exit 0
    fi
    echo "Still running tasks ($i/60), waiting 60s..."
    sleep 60
done
echo "ERROR: PBS still busy after 60 minutes, aborting"
exit 1
EOF
chmod +x /usr/local/bin/stop-proxmox-backup.sh

echo "=== Step 9: Create resticprofile config ==="
mkdir -p /etc/resticprofile
cat > /etc/resticprofile/profiles.yaml << YAML
version: "1"

global:
  default-command: snapshots

pbs-backup:
  repository: "rclone:${RESTICPROFILE_GDRIVE_REMOTE}:${RESTICPROFILE_GDRIVE_PATH}"
  password-file: "${RESTIC_PASSWORD_FILE}"

  backup:
    source:
      - "${PBS_DATASTORE_PATH}"
    schedule: "${RESTIC_BACKUP_SCHEDULE}"
    schedule-permission: system
    run-before:
      - "/usr/local/bin/stop-proxmox-backup.sh"
    run-after:
      - "systemctl start proxmox-backup"
      - "systemctl start proxmox-backup-proxy"
    run-after-fail:
      - "systemctl start proxmox-backup"
      - "systemctl start proxmox-backup-proxy"

  forget:
    keep-last: ${RESTIC_RETENTION_KEEP_LAST}
    keep-daily: ${RESTIC_RETENTION_KEEP_DAILY}
    keep-weekly: ${RESTIC_RETENTION_KEEP_WEEKLY}
    keep-monthly: ${RESTIC_RETENTION_KEEP_MONTHLY}
    prune: true
    schedule: "${RESTIC_FORGET_SCHEDULE}"
    schedule-permission: system
YAML

echo "=== Step 10: Install PVE config backup script ==="
mkdir -p /etc/proxmox-backup-restore
cp "${SCRIPT_DIR}/config.env" /etc/proxmox-backup-restore/config.env
cp "${SCRIPT_DIR}/scripts/backup-pve-config.sh" /usr/local/bin/backup-pve-config.sh
chmod +x /usr/local/bin/backup-pve-config.sh

cat > /etc/systemd/system/pve-config-backup.service << SERVICE
[Unit]
Description=Proxmox host config backup to Google Drive
After=network-online.target

[Service]
Type=oneshot
ExecStart=/usr/local/bin/backup-pve-config.sh
StandardOutput=journal
StandardError=journal
SERVICE

cat > /etc/systemd/system/pve-config-backup.timer << TIMER
[Unit]
Description=Daily Proxmox config backup timer

[Timer]
OnCalendar=${CONFIG_BACKUP_SCHEDULE}
Persistent=true

[Install]
WantedBy=timers.target
TIMER

systemctl daemon-reload
systemctl enable --now pve-config-backup.timer
echo "Config backup timer enabled (${CONFIG_BACKUP_SCHEDULE} daily)"

echo ""
echo "=== restore-1-install.sh COMPLETE ==="
echo ""
echo "Next steps:"
echo "  1. Run: rclone config   (see README - configure remote named '${RESTICPROFILE_GDRIVE_REMOTE}')"
echo "  2. echo 'YOUR-PASSWORD' > ${RESTIC_PASSWORD_FILE} && chmod 600 ${RESTIC_PASSWORD_FILE}"
echo "  3. openssl rand -base64 32 > ${CONFIG_ENCRYPT_PASSWORD_FILE} && chmod 600 ${CONFIG_ENCRYPT_PASSWORD_FILE}"
echo "  4. ./restore-2-auth.sh"
