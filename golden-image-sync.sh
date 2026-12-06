#!/bin/bash
# =============================================================================
# golden-image-sync.sh — copy the newest VERIFIED golden image from the CI
# Google account to your own Google Drive (runs as root on the PVE host,
# daily via golden-image-sync.timer)
#
# CI publishes each tested image to <SRC_REMOTE>/<date>_<commit>/ and writes an
# empty VERIFIED marker last, after `rclone check` passed. This script:
#   1. picks the newest source dir that contains VERIFIED
#   2. does nothing if that dir already exists on the destination
#   3. otherwise copies it, verifies the copy with `rclone check`
#   4. only then prunes the destination to the newest ${KEEP} dirs
#
# The source remote should be a read-only rclone remote (default name
# gdrive-ci-ro); the destination is your normal backup remote (gdrive).
#
# Environment:
#   SRC_REMOTE  default gdrive-ci-ro:bu/golden-image
#   DST_REMOTE  default gdrive:bu/golden-image
#   KEEP        default 3
# Exit codes: 0 ok / nothing to do, 1 copy verification or rclone failure.
# =============================================================================

set -euo pipefail

SRC_REMOTE="${SRC_REMOTE:-gdrive-ci-ro:bu/golden-image}"
DST_REMOTE="${DST_REMOTE:-gdrive:bu/golden-image}"
KEEP="${KEEP:-3}"

log() { echo "golden-image-sync: $*"; }

mapfile -t SRC_DIRS < <(rclone lsf --dirs-only "${SRC_REMOTE}/" | sed 's:/$::' | sort -r)

NEWEST=""
for d in "${SRC_DIRS[@]}"; do
    [ -n "$d" ] || continue
    if rclone lsf --files-only --include VERIFIED "${SRC_REMOTE}/${d}/" | grep -qx VERIFIED; then
        NEWEST="$d"
        break
    fi
    log "skipping ${d} (no VERIFIED marker)"
done

if [ -z "$NEWEST" ]; then
    log "no verified image on the source — nothing to do"
    exit 0
fi

if rclone lsf --dirs-only "${DST_REMOTE}/" | sed 's:/$::' | grep -qxF "$NEWEST"; then
    log "${NEWEST} already on the destination — nothing to do"
    exit 0
fi

log "copying ${NEWEST}"
rclone copy --timeout 30m --retries 3 "${SRC_REMOTE}/${NEWEST}" "${DST_REMOTE}/${NEWEST}"
rclone check "${SRC_REMOTE}/${NEWEST}" "${DST_REMOTE}/${NEWEST}" \
    || { log "ERROR: verification of the copied ${NEWEST} failed — not pruning"; exit 1; }
log "copied and verified ${NEWEST}"

mapfile -t DST_DIRS < <(rclone lsf --dirs-only "${DST_REMOTE}/" | sed 's:/$::' | sort -r)
for ((i=KEEP; i<${#DST_DIRS[@]}; i++)); do
    [ -n "${DST_DIRS[$i]}" ] || continue
    log "removing old image ${DST_DIRS[$i]}"
    rclone purge "${DST_REMOTE}/${DST_DIRS[$i]}"
done
log "done"
