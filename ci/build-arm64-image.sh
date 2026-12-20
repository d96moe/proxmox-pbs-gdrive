#!/bin/bash
# =============================================================================
# ci/build-arm64-image.sh — build the disk image of the arm64 CI template (9002)
#
# Runs on the CI builder VM as root. It needs no access to the PVE host and no
# token: it only produces an image file. publish-template.sh (from the private CI
# tooling repo) uploads and imports it through the least-privilege PVE API; the
# weekly job is ci/Jenkinsfile.template-refresh-arm64.
#
# Result: ${OUT_DIR}/arm64-restore-ci.qcow2 (${DISK_SIZE} virtual) and
# ${OUT_DIR}/arm64-restore-ci.env (what went into it). The image is the VANILLA
# current Debian stable arm64 genericcloud image (codename resolved dynamically,
# not pinned): nothing is customized and nothing is installed. It is never booted
# during the build, so cloud-init gets a genuine first run on every clone; PVE is
# installed later by the consumer jobs (restore-1-install.sh).
#
# Steps:
#   1. resolve the Debian stable codename, find the genericcloud-arm64 daily image
#   2. download it, verify it against the directory's SHA512SUMS
#   3. qemu-img resize to ${DISK_SIZE} (the guest grows its root filesystem on the
#      first boot via cloud-init growpart)
#
# Env:
#   DISK_SIZE    default 32G
#   WORK_DIR     default /srv/ci-build/arm64-template
#   OUT_DIR      default /srv/ci-build/out/arm64
#   IMAGE_BASE   override the cloud image directory URL (tests)
# Exit: 0 built, 1 failed, 2 usage.
# =============================================================================

set -euo pipefail

DISK_SIZE="${DISK_SIZE:-32G}"
WORK_DIR="${WORK_DIR:-/srv/ci-build/arm64-template}"
OUT_DIR="${OUT_DIR:-/srv/ci-build/out/arm64}"
OUT_NAME="arm64-restore-ci"

# ── Input validation ──────────────────────────────────────────────────────────
[[ ${DISK_SIZE} =~ ^[0-9]+G$ ]] || { echo "ERROR: DISK_SIZE must look like 32G" >&2; exit 2; }
case "${WORK_DIR}" in /?*) ;; *) echo "ERROR: WORK_DIR must be an absolute path" >&2; exit 2 ;; esac
case "${OUT_DIR}" in /?*) ;; *) echo "ERROR: OUT_DIR must be an absolute path" >&2; exit 2 ;; esac

# ── Tooling ───────────────────────────────────────────────────────────────────
command -v qemu-img >/dev/null 2>&1 || DEBIAN_FRONTEND=noninteractive apt-get install -y -qq qemu-utils
command -v curl >/dev/null 2>&1 || DEBIAN_FRONTEND=noninteractive apt-get install -y -qq curl

mkdir -p "${WORK_DIR}" "${OUT_DIR}"

# Only plain files live in the work dir (nothing is mounted), but keep the safe
# pattern anyway: never cross a mount point, clean on signals too.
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

# ── Resolve ───────────────────────────────────────────────────────────────────
# Codename resolved dynamically so the template follows whatever Debian calls
# "stable", including future major bumps (matches the Pi 5's real base OS).
echo "=== Step 1: Resolve current Debian stable + image filename ==="
DEBIAN_CODENAME=$(curl -fsSL --retry 5 --retry-all-errors --retry-delay 10 https://deb.debian.org/debian/dists/stable/Release | awk '/^Codename:/{print $2}')
[ -n "${DEBIAN_CODENAME}" ] || { echo "ERROR: could not resolve current Debian stable codename" >&2; exit 1; }
IMAGE_BASE="${IMAGE_BASE:-https://cloud.debian.org/images/cloud/${DEBIAN_CODENAME}/daily/latest}"
IMAGE_FILENAME=$(curl -fsSL --retry 5 --retry-all-errors --retry-delay 10 "${IMAGE_BASE}/" \
    | grep -oE 'debian-[0-9]+-genericcloud-arm64-daily\.qcow2' | sort -u | head -1)
[ -n "${IMAGE_FILENAME}" ] || { echo "ERROR: no genericcloud-arm64-daily image for ${DEBIAN_CODENAME}" >&2; exit 1; }
echo "Debian ${DEBIAN_CODENAME}, image ${IMAGE_FILENAME}"

# ── Download + verify ─────────────────────────────────────────────────────────
echo "=== Step 2: Download + verify SHA512 ==="
curl -fsSL --retry 5 --retry-all-errors --retry-delay 10 -o SHA512SUMS "${IMAGE_BASE}/SHA512SUMS"
curl -fsSL --retry 5 --retry-all-errors --retry-delay 10 -o "${IMAGE_FILENAME}" "${IMAGE_BASE}/${IMAGE_FILENAME}"
# The checksum line for exactly this file must exist, otherwise `sha512sum -c`
# would verify nothing and still succeed.
grep -q " ${IMAGE_FILENAME}\$" SHA512SUMS || { echo "ERROR: ${IMAGE_FILENAME} not listed in SHA512SUMS" >&2; exit 1; }
grep " ${IMAGE_FILENAME}\$" SHA512SUMS | sha512sum -c -

# ── Resize ────────────────────────────────────────────────────────────────────
echo "=== Step 3: qemu-img resize to ${DISK_SIZE} ==="
qemu-img check "${IMAGE_FILENAME}" >/dev/null
qemu-img resize "${IMAGE_FILENAME}" "${DISK_SIZE}"

# ── Result ────────────────────────────────────────────────────────────────────
echo "=== Step 4: Write ${OUT_DIR}/${OUT_NAME}.qcow2 ==="
mv -f "${IMAGE_FILENAME}" "${OUT_DIR}/${OUT_NAME}.qcow2.tmp"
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
echo "  Next: ci/Jenkinsfile.template-refresh-arm64 publishes it (publish-template.sh, PVE API token) as template 9002"
