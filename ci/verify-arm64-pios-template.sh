#!/bin/bash
# =============================================================================
# ci/verify-arm64-pios-template.sh — smoke check of the Pi OS arm64 template (9003)
#
# Used as the `--verify-cmd` of publish-template.sh (private CI tooling repo) by
# ci/Jenkinsfile.template-refresh-arm64-pios. The publish tool has booted a
# throwaway full clone of the staging VM (the smoke VM) with the template's fixed
# CI address; this waits for ssh (full arm64 emulation, the first boot is slow),
# then checks over ssh: Pi OS userland, the swapped kernel running, Pi apt
# sources present, cloud-init done, network + DNS + apt working, /boot/firmware
# mounted. It changes nothing on the VM (the smoke clone is destroyed afterwards,
# nothing is sealed or cleaned).
#
# Env:
#   VM_IP        (required) fixed IP the smoke VM / template clones use
#   GATEWAY      (required) the default gateway the VM must route through
#   SSH_KEY      default /var/lib/jenkins/.ssh/id_ed25519
#   WAIT_TRIES   default 90 (x 10 s = 15 min) for ssh to come up
#   SSH_PORT     default 22 (tests with a port forward)
# Exit: 0 smoke OK, 1 a check failed, 2 usage.
# =============================================================================
set -euo pipefail

VM_IP="${VM_IP:-}"
GATEWAY="${GATEWAY:-}"
SSH_KEY="${SSH_KEY:-/var/lib/jenkins/.ssh/id_ed25519}"
WAIT_TRIES="${WAIT_TRIES:-90}"
SSH_PORT="${SSH_PORT:-22}"
if [ -z "${VM_IP}" ] || [ -z "${GATEWAY}" ]; then
    echo "ERROR: VM_IP and GATEWAY are required" >&2
    exit 2
fi
ipre='^[0-9]{1,3}(\.[0-9]{1,3}){3}$'
[[ ${GATEWAY} =~ $ipre ]] || { echo "ERROR: GATEWAY is not an IPv4 address: ${GATEWAY}" >&2; exit 2; }

SSH_OPTS=(-o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o BatchMode=yes
          -o ConnectTimeout=5 -p "${SSH_PORT}" -i "${SSH_KEY}")

echo "Waiting for ssh on ${VM_IP} (full arm64 emulation, first boot is slow; max $((WAIT_TRIES * 10)) s)..."
up=0
for i in $(seq 1 "${WAIT_TRIES}"); do
    if ssh "${SSH_OPTS[@]}" "root@${VM_IP}" true 2>/dev/null; then
        up=1
        echo "ssh up after ~$((i * 10)) s"
        break
    fi
    sleep 10
done
[ "${up}" -eq 1 ] || { echo "ERROR: no ssh after $((WAIT_TRIES * 10 / 60)) min" >&2; exit 1; }

ssh "${SSH_OPTS[@]}" "root@${VM_IP}" bash -s -- "${GATEWAY}" <<'REMOTE'
set -euo pipefail
gw=$1
fail() { echo "SMOKE FAIL: $*"; exit 1; }
. /etc/os-release
[ -f /etc/rpi-issue ] || fail "not a Raspberry Pi OS userland"
echo "OS:      $PRETTY_NAME / $(head -1 /etc/rpi-issue)"
KV_EXPECTED="$(cat /boot/firmware/ci-boot/KERNEL_VERSION)"
echo "Kernel:  $(uname -r) (expected $KV_EXPECTED)"
[ "$(uname -r)" = "$KV_EXPECTED" ] || fail "unexpected running kernel"
grep -rqs archive.raspberrypi.com /etc/apt/sources.list /etc/apt/sources.list.d/ || fail "Pi apt source missing"
findmnt /boot/firmware >/dev/null || fail "/boot/firmware not mounted"
# exit 2 = done with a recoverable error, which is fine here
ci_rc=0
cloud-init status --wait >/dev/null || ci_rc=$?
{ [ "$ci_rc" -eq 0 ] || [ "$ci_rc" -eq 2 ]; } || fail "cloud-init failed: $(cloud-init status --long)"
ip route show default | grep -F "via ${gw}" >/dev/null || fail "no default route via ${gw}"
getent hosts deb.debian.org >/dev/null || fail "no DNS"
apt-get -qq update || fail "apt update failed"
echo "Network: $(ip -br addr | grep -v '^lo' | tr -s ' ')"
echo "Failed units (informational): $(systemctl --failed --no-legend --plain | awk '{print $1}' | tr '\n' ' ')"
echo "SMOKE OK"
REMOTE
