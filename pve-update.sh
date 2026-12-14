#!/bin/bash
# =============================================================================
# pve-update.sh: guarded package update for a Proxmox VE (+ PBS) host
#
#   pve-update.sh check            preflight only (backups, apt sources, disk)
#   pve-update.sh dry-run          preflight + simulated full-upgrade report
#   pve-update.sh apply [--yes] --dr-verified [--reboot]
#                                  preflight, simulate, upgrade, kernel fallback
#   pve-update.sh post             checks after the reboot (or after apply)
#
# Why a script: the CI DR tests prove that the LATEST packages install and that
# backups restore onto them, but they never upgrade a long-running host in place
# and never touch the real hardware (NIC names, GPU/USB passthrough, Pi boot).
# This script covers the in-place part: it refuses to start while a backup runs
# or when last night's backup is missing, refuses package removals of the core
# stack, and records the running kernel before the upgrade.
#
# Kernel fallback: the old kernel stays installed. If the new one does not boot,
# pick the old one under "Advanced options" in the GRUB menu (needs console
# access), then make it the default with 'proxmox-boot-tool kernel pin <ver>'.
# 'kernel pin --next-boot' is NOT a hang-safe fallback: on GRUB hosts the
# one-shot entry is only cleared by a service of the booted system, so a kernel
# that hangs would be booted again after a power cycle.
#
# It never runs 'apt update': PVE's own daily job (pve-daily-update) refreshes
# the package lists, and the report shows how old they are.
#
# --dr-verified is required for apply: confirm by hand that the latest CI DR run
# for this architecture is green. The host has no access to CI by design.
#
# Raspberry Pi hosts: kernel/firmware/ZFS changes cannot be rolled back
# remotely. apply refuses them unless --allow-pi-kernel is given; hold those
# packages (apt-mark hold) for remote-only periods.
#
# Exit: 0 ok, 1 a check failed / refused, 2 usage.
# =============================================================================
# (set -euo pipefail is applied in the main guard at the bottom, so the spec can source this file)

APT_DIR="${APT_DIR:-/etc/apt}"
OS_RELEASE="${OS_RELEASE:-/etc/os-release}"
STATE_ROOT="${STATE_ROOT:-/var/log/pve-update}"
MAX_BACKUP_AGE_H="${MAX_BACKUP_AGE_H:-30}"
CORE_PKGS='proxmox-ve|pve-manager|pve-cluster|qemu-server|pve-container|proxmox-backup-server|zfsutils-linux|proxmox-kernel-helper|ifupdown2'
REBOOT_PKGS='proxmox-kernel-|pve-firmware|linux-image-|raspi-firmware|raspberrypi-|amd64-microcode|intel-microcode|libc6|systemd|zfs-dkms|zfsutils-linux'

FAILS=0
ok()   { echo "  OK    $*"; }
warn() { echo "  WARN  $*"; }
fail() { echo "  FAIL  $*"; FAILS=$((FAILS + 1)); }

# ---------------------------------------------------------------------------
# Pure helpers (unit-tested in ci/spec/pve_update_spec.sh)
# ---------------------------------------------------------------------------

# sim_summary <apt-get -s output file>: "upgrades new removals"
sim_summary() {
    local f="$1" up new rm
    up=$(grep -cE '^Inst [^ ]+ \[' "$f" || true)
    new=$(grep -cE '^Inst [^ ]+ \(' "$f" || true)
    rm=$(grep -cE '^Remv ' "$f" || true)
    echo "${up} ${new} ${rm}"
}

# sim_core_removals <file>: core packages the upgrade would remove (one per line)
sim_core_removals() {
    grep -E '^Remv ' "$1" | awk '{print $2}' | grep -E "^(${CORE_PKGS})$" || true
}

# sim_key_changes <file>: "pkg old -> new" for core and reboot-relevant packages
sim_key_changes() {
    grep -E '^Inst ' "$1" \
        | grep -E "^Inst ((${CORE_PKGS})|(${REBOOT_PKGS})[^ ]*) " \
        | sed -E 's/^Inst ([^ ]+) \[([^]]+)\] \(([^ ]+) .*/\1 \2 -> \3/; s/^Inst ([^ ]+) \(([^ ]+) .*/\1 (new) -> \2/' \
        || true
}

# sim_needs_reboot <file>: exit 0 if a reboot-relevant package changes
sim_needs_reboot() {
    grep -qE "^Inst (${REBOOT_PKGS})" "$1"
}

# sim_pi_risky <file>: Pi kernel/firmware/ZFS packages that change (one per line)
sim_pi_risky() {
    grep -E '^Inst ' "$1" | awk '{print $2}' \
        | grep -E '^(linux-image-|raspi-firmware|raspberrypi-|rpi-eeprom|zfs-dkms|zfsutils-linux)' || true
}

# running_ids <file with 'qm list' + 'pct list' output>: IDs that were running.
# qm list has the status in column 3, pct list in column 2.
running_ids() {
    awk 'NR > 0 && ($3 == "running" || $2 == "running") && $1 ~ /^[0-9]+$/ {print $1}' "$1"
}

# foreign_suites: enabled apt entries that name ANOTHER Debian release
# (e.g. a bookworm repo on a trixie host). Third-party suites such as "stable"
# or "main" are not Debian codenames and are left alone. Prints "file: suite".
DEBIAN_CODENAMES='buster bullseye bookworm trixie forky duke'
os_codename() {
    # shellcheck source=/dev/null
    (. "${OS_RELEASE}" && echo "${VERSION_CODENAME}")
}
foreign_suites() {
    local codename f
    codename=$(os_codename)
    for f in "${APT_DIR}/sources.list" "${APT_DIR}"/sources.list.d/*.list; do
        [ -f "$f" ] || continue
        grep -E '^[[:space:]]*deb ' "$f" \
            | sed -E 's/\[[^]]*\]//' | awk '{print $3}' \
            | while read -r s; do
                  local base="${s%%[-/]*}"
                  [ "${base}" != "${codename}" ] && [[ " ${DEBIAN_CODENAMES} " == *" ${base} "* ]] \
                      && echo "${f##*/}: ${s}"
              done
    done
    for f in "${APT_DIR}"/sources.list.d/*.sources; do
        [ -f "$f" ] || continue
        # deb822: stanzas separated by blank lines; skip Enabled: no/false
        awk -v cn="${codename}" -v fn="${f##*/}" -v known=" ${DEBIAN_CODENAMES} " '
            function flush() { if (suites != "" && !disabled) { n = split(suites, a, " ");
                for (i = 1; i <= n; i++) { s = a[i]; sub(/[-\/].*/, "", s);
                    if (s != cn && index(known, " " s " ") > 0) print fn ": " a[i] } }
                suites = ""; disabled = 0 }
            /^[[:space:]]*$/ { flush(); next }
            /^Enabled:[[:space:]]*(no|false)/ { disabled = 1 }
            /^Suites:/ { sub(/^Suites:[[:space:]]*/, ""); suites = $0 }
            END { flush() }' "$f"
    done
}

# True if stdin contains PATTERN. Reads ALL input: `producer | grep -q` makes
# grep exit at the first match, the producer then dies of SIGPIPE (141) and,
# under pipefail, the whole pipeline counts as failed - depending only on how
# much the producer still had to write (2026-12-14 false restic FAIL).
stdin_has() { grep -E -- "$1" >/dev/null; }

# ---------------------------------------------------------------------------
# Host checks
# ---------------------------------------------------------------------------

is_pi() { grep -qi 'raspberry pi' /proc/device-tree/model 2>/dev/null; }

preflight() {
    echo "== Preflight ($(hostname), $(pveversion 2>/dev/null | cut -d' ' -f1), kernel $(uname -r))"
    [ "$(id -u)" -eq 0 ] || { fail "must run as root"; return; }
    command -v pveversion >/dev/null || fail "not a Proxmox VE host"

    if pgrep -x vzdump >/dev/null || systemctl is-active --quiet restic-backup.service \
        || systemctl is-active --quiet pve-config-backup.service; then
        fail "a backup is running (vzdump / restic-backup / pve-config-backup) - try later"
    else
        ok "no backup running"
    fi

    # Last vzdump task: index line "UPID:node:...:<starthex>:vzdump:...: <endhex> <status>"
    local last start_hex status age_h
    last=$(grep ':vzdump:' /var/log/pve/tasks/index 2>/dev/null | tail -1 || true)
    if [ -z "${last}" ]; then
        fail "no vzdump task found in the task index"
    else
        start_hex=$(echo "${last}" | cut -d: -f5)
        status=$(echo "${last}" | awk '{print $3, $4}' | sed 's/ *$//')
        age_h=$(( ( $(date +%s) - 16#${start_hex} ) / 3600 ))
        if [[ "${status}" =~ ^(OK|WARNINGS) ]] && [ "${age_h}" -le "${MAX_BACKUP_AGE_H}" ]; then
            ok "last vzdump ${age_h} h ago: ${status}"
        else
            fail "last vzdump ${age_h} h ago: '${status}' (need OK within ${MAX_BACKUP_AGE_H} h)"
        fi
    fi

    if systemctl cat restic-backup.service >/dev/null 2>&1; then
        if journalctl -u restic-backup.service --since "-${MAX_BACKUP_AGE_H}h" --no-pager 2>/dev/null \
            | stdin_has 'restic VM backup complete'; then
            ok "restic offsite backup completed within ${MAX_BACKUP_AGE_H} h"
        else
            fail "no completed restic offsite backup within ${MAX_BACKUP_AGE_H} h"
        fi
    fi

    local foreign
    foreign=$(foreign_suites)
    if [ -n "${foreign}" ]; then
        fail "apt sources for another Debian release (fix before upgrading):"
        echo "${foreign}" | sed 's/^/          /'
    else
        ok "all enabled apt sources match $(os_codename)"
    fi

    local free_root
    free_root=$(df -Pm / | awk 'NR==2 {print $4}')
    [ "${free_root}" -ge 2048 ] && ok "/ has ${free_root} MB free" || fail "/ has only ${free_root} MB free (need 2048)"
    if mountpoint -q /boot/efi; then
        local free_efi
        free_efi=$(df -Pm /boot/efi | awk 'NR==2 {print $4}')
        [ "${free_efi}" -ge 100 ] && ok "/boot/efi has ${free_efi} MB free" || fail "/boot/efi has only ${free_efi} MB free"
    fi

    local lists_age
    lists_age=$(find /var/lib/apt/lists -maxdepth 1 -name '*Packages' -printf '%T@\n' 2>/dev/null | sort -n | tail -1 | cut -d. -f1)
    if [ -n "${lists_age}" ]; then
        lists_age=$(( ( $(date +%s) - lists_age ) / 3600 ))
        [ "${lists_age}" -le 48 ] && ok "package lists refreshed ${lists_age} h ago" \
            || warn "package lists are ${lists_age} h old (pve-daily-update not running?)"
    fi
}

simulate() {
    local sim="$1" up new rm
    apt-get -s -o Debug::NoLocking=1 full-upgrade > "${sim}" 2>/dev/null
    read -r up new rm < <(sim_summary "${sim}")
    echo "== Simulated full-upgrade: ${up} upgraded, ${new} new, ${rm} removed"
    local core
    core=$(sim_core_removals "${sim}")
    if [ -n "${core}" ]; then
        fail "the upgrade would REMOVE core packages: $(echo ${core})"
    elif [ "${rm}" -gt 0 ]; then
        warn "packages to remove: $(grep -E '^Remv ' "${sim}" | awk '{print $2}' | tr '\n' ' ')"
    fi
    echo "-- Core / reboot-relevant changes:"
    sim_key_changes "${sim}" | sed 's/^/     /'
    if sim_needs_reboot "${sim}"; then
        echo "-- A reboot is needed afterwards (kernel/firmware/libc/systemd)."
    else
        echo "-- No reboot needed. Running VMs keep the old QEMU until they are restarted."
    fi
    if is_pi; then
        local risky
        risky=$(sim_pi_risky "${sim}")
        [ -n "${risky}" ] && warn "Raspberry Pi boot-critical packages change: $(echo ${risky})"
    fi
}

# newest installed Proxmox kernel ABI (empty on hosts without proxmox kernels)
newest_kernel() {
    local d
    for d in /lib/modules/*-pve; do [ -d "$d" ] && echo "${d##*/}"; done | sort -V | tail -1
}

apply() {
    local yes=0 dr=0 reboot=0 allow_pi=0
    for a in "$@"; do
        case "$a" in
            --yes) yes=1 ;; --dr-verified) dr=1 ;; --reboot) reboot=1 ;; --allow-pi-kernel) allow_pi=1 ;;
            *) echo "unknown option: $a" >&2; exit 2 ;;
        esac
    done
    [ "${dr}" -eq 1 ] || { echo "Refusing: confirm the latest CI DR run is green and pass --dr-verified." >&2; exit 1; }

    preflight
    local ts state sim
    ts=$(date +%Y%m%d-%H%M%S); state="${STATE_ROOT}/${ts}"; mkdir -p "${state}"
    sim="${state}/simulation.txt"
    simulate "${sim}"
    if is_pi && [ -n "$(sim_pi_risky "${sim}")" ] && [ "${allow_pi}" -eq 0 ]; then
        fail "Pi kernel/firmware/ZFS would change; hold them or pass --allow-pi-kernel (only on site)"
    fi
    [ "${FAILS}" -eq 0 ] || { echo "== ${FAILS} check(s) failed - nothing changed. State: ${state}"; exit 1; }

    if [ "${yes}" -eq 0 ]; then
        read -r -p "Proceed with the upgrade? [y/N] " ans
        [ "${ans}" = y ] || [ "${ans}" = Y ] || { echo "Aborted - nothing changed."; exit 1; }
    fi

    local running
    running=$(uname -r)
    pveversion -v > "${state}/pveversion-before.txt" 2>&1 || true
    dpkg -l > "${state}/dpkg-before.txt"
    { qm list 2>/dev/null; pct list 2>/dev/null; } > "${state}/guests-before.txt"
    echo "${running}" > "${state}/kernel-before.txt"

    echo "== Upgrading (log: ${state}/apt.log)"
    DEBIAN_FRONTEND=noninteractive apt-get -y \
        -o Dpkg::Options::=--force-confdef -o Dpkg::Options::=--force-confold \
        full-upgrade 2>&1 | tee "${state}/apt.log"
    pveversion -v > "${state}/pveversion-after.txt" 2>&1 || true

    local after
    after=$(newest_kernel)
    if [ -n "${after}" ] && [ "${after}" != "${running}" ]; then
        echo "${after}" > "${state}/kernel-new.txt"
        echo "== New kernel ${after} installed; ${running} stays installed as the fallback."
        echo "   If the host does not come back: at the console choose GRUB > Advanced options >"
        echo "   ${running}, then run: proxmox-boot-tool kernel pin ${running}"
    fi
    if sim_needs_reboot "${sim}"; then
        if [ "${reboot}" -eq 1 ]; then
            echo "== Rebooting in 10 s"; sleep 10; systemctl reboot
        else
            echo "== Reboot needed. Run 'systemctl reboot', then 'pve-update.sh post'."
        fi
    else
        post
    fi
}

post() {
    echo "== Post checks ($(hostname), kernel $(uname -r))"
    local newest pinned
    newest=$(newest_kernel)
    pinned=$(cat /etc/kernel/proxmox-boot-pin 2>/dev/null || true)
    if [ -n "${pinned}" ]; then
        warn "kernel ${pinned} is pinned; remove with 'proxmox-boot-tool kernel unpin' once the newest works"
    elif [ -n "${newest}" ] && [ "$(uname -r)" != "${newest}" ]; then
        fail "running $(uname -r) but ${newest} is installed: not rebooted yet, or the new kernel failed to boot"
    else
        ok "running the newest installed kernel $(uname -r)"
    fi

    local s
    for s in pve-cluster pvedaemon pveproxy pvestatd pvescheduler proxmox-backup proxmox-backup-proxy pve-agent; do
        systemctl cat "${s}.service" >/dev/null 2>&1 || continue
        systemctl is-active --quiet "${s}" && ok "${s} active" || fail "${s} is not active"
    done

    local failed
    failed=$(systemctl --failed --no-legend --plain 2>/dev/null | awk '{print $1}' | tr '\n' ' ')
    [ -z "${failed// /}" ] && ok "no failed systemd units" || warn "failed units: ${failed}"

    local id
    for id in $(qm list 2>/dev/null | awk 'NR>1 {print $1}'); do
        qm config "${id}" 2>/dev/null | stdin_has '^onboot: 1' || continue
        qm status "${id}" | stdin_has running && ok "VM ${id} running" || fail "VM ${id} (onboot) is not running"
    done
    for id in $(pct list 2>/dev/null | awk 'NR>1 {print $1}'); do
        pct config "${id}" 2>/dev/null | stdin_has '^onboot: 1' || continue
        pct status "${id}" | stdin_has running && ok "CT ${id} running" || fail "CT ${id} (onboot) is not running"
    done

    # Guests that ran before the update but not now: usually a guest without
    # onboot that was started by hand or by a job. Warn only: short-lived CI
    # guests may be gone on purpose.
    local state st
    state=$(ls -td "${STATE_ROOT}"/*/ 2>/dev/null | head -1 || true)
    if [ -n "${state}" ] && [ -f "${state}guests-before.txt" ]; then
        for id in $(running_ids "${state}guests-before.txt"); do
            st=$(qm status "${id}" 2>/dev/null || pct status "${id}" 2>/dev/null || echo "status: gone")
            case "${st}" in
                *running*) ;;
                *) warn "guest ${id} was running before the update, now '${st#status: }' (no onboot?)" ;;
            esac
        done
    fi

    local bad
    bad=$(pvesm status 2>/dev/null | awk 'NR>1 && $3 != "active" {print $1"("$3")"}' | tr '\n' ' ')
    [ -z "${bad// /}" ] && ok "all storages active" || warn "storages not active: ${bad}"

    echo "== ${FAILS} failed check(s). Also confirm by hand: HA reachable, passthrough guests work, tonight's backups green."
    [ "${FAILS}" -eq 0 ]
}

main() {
    case "${1:-}" in
        check)   preflight; echo "== ${FAILS} failed check(s)"; [ "${FAILS}" -eq 0 ] ;;
        dry-run) preflight; simulate "$(mktemp)"; echo "== ${FAILS} failed check(s)"; [ "${FAILS}" -eq 0 ] ;;
        apply)   shift; apply "$@" ;;
        post)    post ;;
        *) sed -n '3,9p' "$0" | sed 's/^# \{0,1\}//'; exit 2 ;;
    esac
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
    set -euo pipefail
    main "$@"
fi
