#!/bin/bash
# =============================================================================
# backup-scope-guard.sh: check that the vzdump backup jobs select exactly the
# right guests (runs as root on the PVE host, daily via backup-scope-guard.timer,
# shortly before the nightly backup)
#
# ERROR   when an enabled backup job selects a template or a member of an
#         excluded pool (default: pool "ci"). CI guests are rebuilt from scripts.
#         Backing them up fills PBS: a CI builder that rewrites its disk all day
#         made the nightly backup run out of space and fail for production guests too.
# WARNING when a guest that is NOT excluded (a production guest) is not selected
#         by any enabled backup job, e.g. a new VM nobody ticked in the job.
#
# Results go out through the PVE notification system (PVE::Notify, template
# "backup-scope-guard", field type=backup-scope-guard), so whatever targets and
# matchers the host has (mail, webhook, ...) deliver them. The template files
# are installed by this script if missing.
#
# A VMID removed from a job by `qm destroy --purge` is NOT re-added by anything:
# this guard is what notices.
#
# Environment:
#   EXCLUDE_POOLS  space-separated pools that must never be backed up (default "ci")
#   IGNORE_VMIDS   space-separated VMIDs that are deliberately not backed up
#                  (silences the warning for them; default empty)
#   NOTIFY         1 = send a notification on problems (default 1), 0 = only print
# Exit codes: 0 ok or warnings only, 1 error (CI guest selected), 2 cannot read.
# =============================================================================

set -euo pipefail

EXCLUDE_POOLS="${EXCLUDE_POOLS:-ci}"
IGNORE_VMIDS="${IGNORE_VMIDS:-}"
NOTIFY="${NOTIFY:-1}"
TEMPLATE_DIR="${TEMPLATE_DIR:-/etc/pve/notification-templates/default}"

log() { echo "backup-scope-guard: $*"; }

JOBS=$(pvesh get /cluster/backup --output-format json) || { log "cannot read /cluster/backup"; exit 2; }
GUESTS=$(pvesh get /cluster/resources --type vm --output-format json) || { log "cannot read /cluster/resources"; exit 2; }

# The analysis prints lines "ERROR <text>" / "WARNING <text>" / "OK <text>".
REPORT=$(JOBS="$JOBS" GUESTS="$GUESTS" EXCLUDE_POOLS="$EXCLUDE_POOLS" IGNORE_VMIDS="$IGNORE_VMIDS" python3 - <<'PY'
import json, os

jobs = json.loads(os.environ["JOBS"])
guests = {int(g["vmid"]): g for g in json.loads(os.environ["GUESTS"])}
ex_pools = set(os.environ["EXCLUDE_POOLS"].split())
ignore = {int(v) for v in os.environ["IGNORE_VMIDS"].split()}

def ids(s):
    return {int(v) for v in str(s or "").split(",") if v.strip().isdigit()}

def label(v):
    g = guests.get(v, {})
    return f'{v} ({g.get("name", "?")})'

excluded = {v for v, g in guests.items() if g.get("template") or g.get("pool") in ex_pools}
covered = set()
errors, warnings = [], []
for j in jobs:
    if not int(j.get("enabled", 1)):
        continue
    if int(j.get("all", 0)):
        sel = set(guests) - ids(j.get("exclude"))
    elif j.get("pool"):
        sel = {v for v, g in guests.items() if g.get("pool") == j["pool"]}
    else:
        sel = ids(j.get("vmid"))
    covered |= sel
    bad = sorted(sel & excluded)
    if bad:
        why = "template or pool " + "/".join(sorted(ex_pools))
        errors.append(f'job {j.get("id", "?")} selects {why} guests: ' + ", ".join(label(v) for v in bad))

missing = sorted(set(guests) - excluded - covered - ignore)
if missing:
    warnings.append("not in any backup job: " + ", ".join(label(v) for v in missing))

for e in errors:
    print("ERROR " + e)
for w in warnings:
    print("WARNING " + w)
if not errors and not warnings:
    print(f"OK {len(covered - excluded)} guests backed up, {len(excluded)} CI/template guests excluded")
PY
)

printf '%s\n' "$REPORT" | sed 's/^/backup-scope-guard: /'

severity=""
if grep -q '^ERROR ' <<<"$REPORT"; then severity=error
elif grep -q '^WARNING ' <<<"$REPORT"; then severity=warning
fi

if [ -n "$severity" ] && [ "$NOTIFY" = 1 ]; then
    if [ ! -f "$TEMPLATE_DIR/backup-scope-guard-subject.txt.hbs" ]; then
        mkdir -p "$TEMPLATE_DIR"
        printf '%s' '{{ title }}' > "$TEMPLATE_DIR/backup-scope-guard-subject.txt.hbs"
        printf '%s\n' '{{ message }}' > "$TEMPLATE_DIR/backup-scope-guard-body.txt.hbs"
    fi
    TITLE="Backup scope guard: ${severity}" MESSAGE="$(grep -E '^(ERROR|WARNING) ' <<<"$REPORT")" \
        SEV="$severity" HOST_SHORT="$(hostname -s)" \
        perl -MPVE::Notify -e 'PVE::Notify::notify($ENV{SEV}, "backup-scope-guard",
            { title => $ENV{TITLE}, message => $ENV{MESSAGE} },
            { type => "backup-scope-guard", hostname => $ENV{HOST_SHORT} })' \
        || log "WARNING: sending the notification failed"
fi

[ "$severity" = error ] && exit 1
exit 0
