#!/usr/bin/env bash
# =============================================================================
# pve-vm-guard.sh — guarded removal of a leftover CI VM through the PVE API.
#
# usage: pve-vm-guard.sh heal|cleanup <vmid> <expected-vm-name>
#
# Needs PVE_API_BIN (path to pve-api from the private CI tooling checkout) and
# the pve-api environment (PVE_API_URL PVE_NODE PVE_TOKEN_FILE PVE_CA).
#
#   heal    before a clone: a VM already sitting on <vmid> is a stale leftover.
#           It is destroyed, but ONLY if it is not a template and carries the
#           expected name; anything else fails the build (never destroy what
#           we do not recognise). exists exit 13 (visible but not permitted)
#           fails too.
#   cleanup post{always}: same guard, but it never fails the build — every
#           problem is a warning (the next run's heal step catches leftovers).
# =============================================================================
set -uo pipefail

mode=${1:-}
id=${2:-}
want=${3:-}
case $mode in heal | cleanup) ;; *)
    echo "usage: $0 heal|cleanup <vmid> <expected-vm-name>" >&2
    exit 2
    ;;
esac
[[ $id =~ ^[0-9]+$ && -n $want ]] || {
    echo "usage: $0 heal|cleanup <vmid> <expected-vm-name>" >&2
    exit 2
}

problem() { # <message>: fail in heal mode, warn in cleanup mode
    if [ "$mode" = heal ]; then
        echo "ERROR: $*" >&2
        exit 1
    fi
    echo "WARNING: $* (VM left in place; the next run's heal step handles it)" >&2
    exit 0
}

if [ -z "${PVE_API_BIN:-}" ] || [ ! -x "$PVE_API_BIN" ]; then
    problem "pve-api not available (PVE_API_BIN unset or not executable)"
fi
api() { "$PVE_API_BIN" "$@"; }

api exists "$id"
rc=$?
case $rc in
0) ;;
1)
    echo "VM $id is absent - nothing to do"
    exit 0
    ;;
13) problem "VM $id is visible but not permitted for the CI token (exists rc=13) - refusing to touch it" ;;
*) problem "cannot determine whether VM $id exists (exists rc=$rc)" ;;
esac

cfg=$(api config "$id") || problem "cannot read config of VM $id"
is_template=$(jq -r '.template // 0' <<<"$cfg" 2>/dev/null) || problem "cannot parse config of VM $id"
name=$(jq -r '.name // ""' <<<"$cfg" 2>/dev/null) || problem "cannot parse config of VM $id"
if [ "$is_template" = 1 ]; then
    problem "VM $id is a template - refusing to destroy it"
fi
if [ "$name" != "$want" ]; then
    problem "VM $id is named '$name', expected '$want' - refusing to destroy it"
fi

echo "Destroying VM $id ($name)"
api stop "$id" || echo "(stop failed or VM already stopped - continuing)" >&2
if ! api wait-stopped "$id" 120; then
    problem "VM $id did not stop within 120 s"
fi
if ! api destroy "$id"; then
    problem "destroy of VM $id failed"
fi
echo "VM $id destroyed"
