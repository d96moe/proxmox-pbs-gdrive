#!/bin/bash
# =============================================================================
# ci/setup-builder-vm.sh — create the persistent CI builder VM (VM 9020)
#
# The builder is where all disk-image work happens (downloading OS images,
# loop-mounting, GRUB, seed files, arm64 qemu-user chroots). The PVE host
# itself only runs VM operations (import/clone/start/template) on the
# finished artifacts — no image surgery on the hypervisor.
#
# Persistent and always on (onboot=1): it is created ONCE by this script and
# then just waits for work, so `ssh` into it is instant. It is disposable in
# the sense that it can be destroyed and recreated from this script + the
# provisioning script at any time — nothing on it is precious.
#
# Runs on the trusted Jenkins controller (or any host that holds the PVE API
# token file) and talks to PVE ONLY through the least-privilege `pve-api`
# client (curl + jq) — never as root on the PVE host. The Debian 13 (trixie)
# genericcloud image is downloaded here, verified against SHA512SUMS, uploaded
# as an import volume on storage `ci`, imported into the new VM and the import
# volume deleted again (also on any failure, via the exit trap).
#
# Refuses to overwrite an existing VM unless FORCE=1.
#
# Environment:
#   PVE_API_URL, PVE_NODE, PVE_TOKEN_FILE   required (pve-api)
#   PVE_CA                                  CA file for pve-api (required by it)
#   PVE_API_BIN       pve-api path; default tools/proxmox-ci/pve-api/pve-api
#                     relative to the repo root
#   VM_IP, GATEWAY    required, no defaults (/24 is assumed)
#   VM_ID             default 9020
#   VM_NAME           default ci-builder (a staging builder uses ci-builder-staging).
#                     FORCE only ever destroys a VM whose name starts with ci-builder.
#   MAC               optional fixed MAC for net0 (the rebuild job keeps the old one,
#                     so UniFi keeps seeing the same client)
#   NAMESERVER        default 8.8.8.8
#   JENKINS_PUBKEY_FILE  default /var/lib/jenkins/.ssh/id_ed25519.pub
#   EXTRA_PUBKEYS     optional extra pubkeys (one per line), e.g. a workstation
#   FORCE=1           stop + destroy an existing VM, then recreate it
#
#   VM_IP=... GATEWAY=... bash ci/setup-builder-vm.sh
#   FORCE=1 VM_IP=... GATEWAY=... bash ci/setup-builder-vm.sh
# Then provision from a machine that can SSH to it:
#   ssh root@<VM_IP> bash -s < ci/provision-builder.sh
#
# Rebuilding the builder: the Jenkins job trusted/proxmox-ci-builder-rebuild
# (ci/Jenkinsfile.builder-rebuild, monthly) does it. It builds, provisions and
# smoke-tests a staging builder 9021 first, then FORCE-recreates 9020 under the
# locks of every job that uses the builder. By hand (builder lost): run that
# job, or FORCE=1 VM_ID=9020 VM_IP=... GATEWAY=... this script + provision.
# =============================================================================

set -euo pipefail

REPO_ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
API="${PVE_API_BIN:-${REPO_ROOT}/tools/proxmox-ci/pve-api/pve-api}"

VM_ID="${VM_ID:-9020}"
VM_NAME="${VM_NAME:-ci-builder}"
MAC="${MAC:-}"
VM_IP="${VM_IP:-}"
GATEWAY="${GATEWAY:-}"
NAMESERVER="${NAMESERVER:-8.8.8.8}"   # same as the other CI VMs
STORAGE="ci"                          # the only storage the API token may allocate on
DISK_SIZE="60G"
JENKINS_PUBKEY_FILE="${JENKINS_PUBKEY_FILE:-/var/lib/jenkins/.ssh/id_ed25519.pub}"
# Extra pubkeys (one per line) besides Jenkins', e.g. a developer workstation
EXTRA_PUBKEYS="${EXTRA_PUBKEYS:-}"
IMAGE_BASE="https://cloud.debian.org/images/cloud/trixie/latest"
IMAGE_FILENAME="debian-13-genericcloud-amd64.qcow2"

die() { echo "ERROR: $*" >&2; exit 1; }
step() { echo "== $*"; }

[[ ${VM_ID} =~ ^[0-9]+$ ]] || die "VM_ID must be numeric"
[[ ${VM_NAME} == ci-builder* ]] || die "VM_NAME must start with ci-builder"
[ -z "${MAC}" ] || [[ ${MAC} =~ ^([0-9A-Fa-f]{2}:){5}[0-9A-Fa-f]{2}$ ]] || die "MAC is not a MAC address: ${MAC}"
[ -n "${PVE_NODE:-}" ] || die "PVE_NODE is required"
[ -n "${VM_IP}" ] || die "VM_IP is required (free IP for the builder)"
[ -n "${GATEWAY}" ] || die "GATEWAY is required"
[ -x "${API}" ] || die "pve-api not found/executable: ${API} (set PVE_API_BIN)"
[ -r "${JENKINS_PUBKEY_FILE}" ] || die "Jenkins pubkey file not readable: ${JENKINS_PUBKEY_FILE}"
for c in curl jq sha512sum; do command -v "$c" >/dev/null 2>&1 || die "$c is required"; done

IMPORT_NAME="builder-${VM_ID}.qcow2"
IMPORT_SRC="${STORAGE}:import/${IMPORT_NAME}"
# '/' in a volid must be %2F in a URL path
IMPORT_PATH="/nodes/${PVE_NODE}/storage/${STORAGE}/content/${STORAGE}:import%2F${IMPORT_NAME}"
WORKDIR=$(mktemp -d)

delete_import() { "${API}" raw DELETE "${IMPORT_PATH}" >/dev/null 2>&1 || true; }

# shellcheck disable=SC2317  # invoked via trap
cleanup() {
    local rc=$?
    trap - EXIT
    delete_import
    rm -rf "${WORKDIR}"
    exit "${rc}"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
trap 'exit 129' HUP

step "1. existing VM ${VM_ID}?"
rc=0
"${API}" exists "${VM_ID}" >/dev/null 2>&1 || rc=$?
case ${rc} in
0)
    if [ "${FORCE:-0}" != "1" ]; then
        echo "VM ${VM_ID} already exists — nothing to do (FORCE=1 to recreate)."
        exit 0
    fi
    # Never FORCE-destroy something that is not a builder (wrong VM_ID, template, ...).
    cfg=$("${API}" config "${VM_ID}") || die "cannot read config of VM ${VM_ID}"
    old_name=$(jq -r '.name // ""' <<<"${cfg}")
    [[ ${old_name} == ci-builder* ]] || die "refusing FORCE: VM ${VM_ID} is '${old_name}', not a ci-builder*"
    [ "$(jq -r '.template // 0' <<<"${cfg}")" = 0 ] || die "refusing FORCE: VM ${VM_ID} is a template"
    echo "FORCE=1: destroying existing VM ${VM_ID} (${old_name})"
    "${API}" stop "${VM_ID}" 2>/dev/null || true
    "${API}" wait-stopped "${VM_ID}" 120
    "${API}" set "${VM_ID}" protection=0 >/dev/null 2>&1 || true
    "${API}" destroy "${VM_ID}"
    ;;
1) ;;
*) die "cannot tell whether VM ${VM_ID} exists (pve-api exists exit ${rc})" ;;
esac

step "2. download + verify ${IMAGE_FILENAME}"
curl -fsSL -o "${WORKDIR}/SHA512SUMS" "${IMAGE_BASE}/SHA512SUMS"
curl -fsSL -o "${WORKDIR}/${IMAGE_FILENAME}" "${IMAGE_BASE}/${IMAGE_FILENAME}"
# The checksum line for exactly this file must exist, otherwise `sha512sum -c`
# would silently check nothing.
grep -q " ${IMAGE_FILENAME}\$" "${WORKDIR}/SHA512SUMS" || die "${IMAGE_FILENAME} not listed in SHA512SUMS"
(cd "${WORKDIR}" && grep " ${IMAGE_FILENAME}\$" SHA512SUMS | sha512sum -c -)

step "3. upload as ${IMPORT_SRC}"
delete_import
"${API}" upload "${WORKDIR}/${IMAGE_FILENAME}" "${IMPORT_NAME}"

step "4. create VM ${VM_ID} (${VM_NAME}, pool ci)"
# cpuunits 50 (default 100; HA + the Windows daily driver have 200): CI yields the CPU under contention (2026-11-30).
"${API}" create "${VM_ID}" \
    cpuunits=50 \
    name="${VM_NAME}" \
    description="Persistent CI builder: all disk-image work happens here, never on the PVE host. Rebuild: ci/setup-builder-vm.sh + ci/provision-builder.sh" \
    cpu=host \
    cores=8 \
    memory=4096 \
    balloon=1024 \
    net0="virtio${MAC:+=${MAC}},bridge=vmbr1" \
    ostype=l26 \
    scsihw=virtio-scsi-single \
    serial0=socket \
    vga=serial0 \
    agent=enabled=1 \
    onboot=1

# Tags only after create: on create PVE checks them against /vms/<id>, before the
# VM is a pool member, so the pool-scoped token gets 403 VM.Config.Options.
"${API}" set "${VM_ID}" "tags=ci;builder"

step "5. import disk, boot order, resize to ${DISK_SIZE}"
"${API}" set "${VM_ID}" "scsi0=${STORAGE}:0,import-from=${IMPORT_SRC},discard=on,iothread=1"
delete_import
"${API}" set "${VM_ID}" boot=order=scsi0
"${API}" resize "${VM_ID}" scsi0 "${DISK_SIZE}"

step "6. cloud-init + start"
SSHKEYS=$({ cat "${JENKINS_PUBKEY_FILE}"; [ -n "${EXTRA_PUBKEYS}" ] && printf '\n%s\n' "${EXTRA_PUBKEYS}"; true; } \
    | grep -v '^[[:space:]]*$' | jq -rRs '@uri')
[ -n "${SSHKEYS}" ] || die "no SSH public keys to inject"
"${API}" set "${VM_ID}" "ide2=${STORAGE}:cloudinit,media=cdrom"
"${API}" set "${VM_ID}" \
    ciuser=root \
    "ipconfig0=ip=${VM_IP}/24,gw=${GATEWAY}" \
    "nameserver=${NAMESERVER}" \
    "sshkeys=${SSHKEYS}"
"${API}" start "${VM_ID}"

echo ""
echo "=== Builder VM ${VM_ID} (${VM_NAME}) started at ${VM_IP} ==="
echo "    Next: ssh root@${VM_IP} bash -s < ci/provision-builder.sh"
