#!/bin/bash
# =============================================================================
# ci/verify-x86-template.sh — boot check + seal of the x86 template staging VM
#
# Used as the `--verify-cmd` of publish-template.sh (private CI tooling repo) by
# ci/Jenkinsfile.template-refresh: the freshly imported staging VM has booted
# once; this waits for ssh, checks that Proxmox VE really came up, and then
# resets the per-instance state (cloud-init, machine-id) so every clone of the
# template gets a genuine first boot. The caller shuts the VM down afterwards.
#
# Env:
#   VM_IP        (required) fixed IP the template's clones use
#   SSH_KEY      default /var/lib/jenkins/.ssh/id_ed25519
#   WAIT_TRIES   default 48 (x 5 s) for ssh to come up
#   SSH_PORT     default 22 (tests with a port forward)
#   EXPECT_IP    default VM_IP
# Exit: 0 verified and sealed, 1 a check failed, 2 usage.
# =============================================================================
set -euo pipefail

VM_IP="${VM_IP:-}"
SSH_KEY="${SSH_KEY:-/var/lib/jenkins/.ssh/id_ed25519}"
WAIT_TRIES="${WAIT_TRIES:-48}"
SSH_PORT="${SSH_PORT:-22}"
EXPECT_IP="${EXPECT_IP:-${VM_IP}}"   # the address vmbr0 must carry (differs from VM_IP only in port-forward tests)
[ -n "${VM_IP}" ] || { echo "ERROR: VM_IP is required" >&2; exit 2; }

SSH_OPTS=(-o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o BatchMode=yes
          -o ConnectTimeout=5 -p "${SSH_PORT}" -i "${SSH_KEY}")

echo "Waiting for ssh on the staging VM (max $((WAIT_TRIES * 5)) s)..."
up=0
for i in $(seq 1 "${WAIT_TRIES}"); do
    if ssh "${SSH_OPTS[@]}" "root@${VM_IP}" true 2>/dev/null; then
        up=1
        echo "ssh up (attempt ${i})"
        break
    fi
    sleep 5
done
[ "${up}" -eq 1 ] || { echo "ERROR: staging VM did not become reachable over ssh" >&2; exit 1; }

ssh "${SSH_OPTS[@]}" "root@${VM_IP}" bash -s -- "${EXPECT_IP}" <<'REMOTE'
set -euo pipefail
ip_expected=$1
fail() { echo "VERIFY FAIL: $*" >&2; exit 1; }

# cloud-init's own bootstrap holds the apt/dpkg locks; exit 2 = done with a
# recoverable error (common on cloud images), which is fine here.
# Bounded: a boot that never finishes (e.g. pve-cluster down -> pve-sdn-commit waits
# forever for pmxcfs, template-refresh #38) must fail here, not eat the job timeout.
ci_rc=0
timeout 600 cloud-init status --wait >/dev/null 2>&1 || ci_rc=$?
[ "$ci_rc" -ne 124 ] || fail "cloud-init did not finish within 600 s: $(systemctl list-jobs --no-legend | head -5 | tr '\n' ';')"
# cloud-init is disabled in this image, so the wait above returns at once and ssh
# can answer ~10 s after power-on, before pve-cluster has started (#45). Wait for
# it, bounded; on failure print what is needed to tell a slow start from a real
# hostname / /etc/hosts problem.
for _ in $(seq 1 24); do
    systemctl is-active --quiet pve-cluster && break
    systemctl is-failed --quiet pve-cluster && break
    sleep 5
done
if ! systemctl is-active --quiet pve-cluster; then
    echo "--- pve-cluster diagnostics: hostname=$(hostname) state=$(systemctl is-active pve-cluster) uptime=$(cut -d' ' -f1 /proc/uptime)s" >&2
    grep -vE '^\s*(#|$)' /etc/hosts >&2 || true
    journalctl -b -u pve-cluster --no-pager -n 20 >&2 || true
    fail "pve-cluster is not active after 120 s (hostname vs /etc/hosts?)"
fi

pvesh get /version || fail "pvesh get /version failed (Proxmox VE not working)"
ip -br addr show vmbr0 | grep -qF "${ip_expected}/" || fail "vmbr0 does not carry ${ip_expected}"
# On its first boot pve-cluster moves root's authorized_keys into /etc/pve and leaves a symlink.
# /etc/pve may not be mounted on a clone (no quorum), so a dangling symlink would break key
# auth for any new ssh connection. Materialise it back into a real file (the keys are readable
# right now, while /etc/pve is mounted).
grep -q "^ssh-" /root/.ssh/authorized_keys || fail "no ssh key in authorized_keys"
if [ -L /root/.ssh/authorized_keys ]; then
    cat /root/.ssh/authorized_keys > /root/.ssh/authorized_keys.real
    rm -f /root/.ssh/authorized_keys
    mv /root/.ssh/authorized_keys.real /root/.ssh/authorized_keys
    chmod 600 /root/.ssh/authorized_keys
fi
[ ! -L /root/.ssh/authorized_keys ] || fail "authorized_keys is still a symlink"
ls /etc/apt/sources.list.d/*enterprise* >/dev/null 2>&1 && fail "enterprise apt repo still present"
# Every consumer job starts with apt; a template without DNS breaks all of them
# (proxmox-ci-backup #296 / proxmox-ci-dr #75).
getent hosts deb.debian.org >/dev/null || fail "no DNS on the template (resolv.conf: $(readlink -f /etc/resolv.conf))"
# Right after boot PVE's own pve-daily-update (pveupdate) runs apt-get update and holds
# /var/lib/apt/lists/lock; a plain apt-get update then fails at once (template-refresh #47,
# 2026-12-20). Retry only on that lock error, up to ~5 min; any other error fails directly.
apt_ok=
for i in $(seq 1 20); do
    if out=$(timeout 120 apt-get update -qq 2>&1); then apt_ok=1; break; fi
    case "$out" in
        *"Could not get lock"*) echo "apt lists locked by another apt run, waiting ($i/20)..."; sleep 15 ;;
        *) printf '%s\n' "$out" >&2; break ;;
    esac
done
[ -n "$apt_ok" ] || fail "apt-get update failed on the template"

echo "Resetting cloud-init state so clones get a genuine first boot..."
cloud-init clean --logs --seed
truncate -s0 /etc/machine-id
sync
echo "VERIFY OK"
REMOTE
