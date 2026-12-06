#!/bin/bash
# =============================================================================
# ci/push-ci-secrets.sh — install CI-only secrets on a CI VM
#
# Usage: ci/push-ci-secrets.sh <ssh-target>        (e.g. root@<vm-ip>)
#
# Environment (all injected by Jenkins withCredentials):
#   CI_RCLONE_CONF  path to the CI rclone.conf (remote "gdrive")
#   CI_RESTIC_PW    restic repository password (value)
#   CI_ENCRYPT_PW   config tarball encryption password (value)
#   SSH_OPTS        optional extra ssh options (word-split)
#
# Secrets travel ONLY via ssh stdin — never in argv, never echoed.
# Password files are written without a trailing newline: restic's
# --password-file and `openssl -pass file:` both accept that.
# Exit codes: 0 ok, 2 bad usage / missing input.
# =============================================================================
set -euo pipefail

TARGET="${1:-}"
if [ -z "$TARGET" ]; then
    echo "Usage: $0 <ssh-target>" >&2
    exit 2
fi

for v in CI_RCLONE_CONF CI_RESTIC_PW CI_ENCRYPT_PW; do
    if [ -z "${!v:-}" ]; then
        echo "ERROR: required variable $v is unset or empty" >&2
        exit 2
    fi
done
if [ ! -s "$CI_RCLONE_CONF" ]; then
    echo "ERROR: CI_RCLONE_CONF does not point to a non-empty file" >&2
    exit 2
fi

# shellcheck disable=SC2206  # intentional word-splitting of SSH_OPTS
SSH_ARGS=(${SSH_OPTS:-})

remote_write() { # <remote-path>; secret on stdin
    ssh "${SSH_ARGS[@]}" "$TARGET" "umask 077; cat > $1"
}

ssh "${SSH_ARGS[@]}" "$TARGET" "mkdir -p /root/.config/rclone /etc/resticprofile" </dev/null

remote_write /root/.config/rclone/rclone.conf < "$CI_RCLONE_CONF"
printf '%s' "$CI_RESTIC_PW" | remote_write /etc/resticprofile/restic-password
printf '%s' "$CI_ENCRYPT_PW" | remote_write /etc/resticprofile/config-encrypt-password

echo "CI-only secrets installed on target"
