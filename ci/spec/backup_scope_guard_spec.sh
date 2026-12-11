#!/bin/bash
# =============================================================================
# ci/spec/backup_scope_guard_spec.sh: unit tests for backup-scope-guard.sh
#
# pvesh, perl and hostname are replaced by PATH stubs. pvesh serves fake job
# and guest lists from environment variables; perl records that a notification
# was sent and with which severity. No PVE host needed.
# Run locally (spec_helper only needs a config.env to exist):
#   SCRIPTS_DIR=$(mktemp -d); : > $SCRIPTS_DIR/config.env; shellspec --shell bash ci/spec/backup_scope_guard_spec.sh
# =============================================================================

SCRIPT="$PWD/backup-scope-guard.sh"

GUESTS_JSON='[
 {"vmid":100,"name":"win","type":"qemu"},
 {"vmid":101,"name":"ha","type":"qemu"},
 {"vmid":199,"name":"gui","type":"lxc"},
 {"vmid":9001,"name":"tpl-x86","type":"qemu","template":1,"pool":"ci"},
 {"vmid":9020,"name":"ci-builder","type":"qemu","pool":"ci"},
 {"vmid":9500,"name":"stray-tpl","type":"qemu","template":1}
]'

setup_stub() {
    WORK="$(mktemp -d)"
    mkdir -p "$WORK/bin" "$WORK/tpl"
    cat > "$WORK/bin/pvesh" <<'STUB'
#!/bin/bash
case "$2" in
    /cluster/backup) [ "${STUB_PVESH_FAIL:-0}" = 1 ] && exit 1; printf '%s' "$STUB_JOBS" ;;
    /cluster/resources) printf '%s' "$STUB_GUESTS" ;;
esac
STUB
    cat > "$WORK/bin/perl" <<'STUB'
#!/bin/bash
printf '%s|%s\n' "$SEV" "$MESSAGE" >> "$STUB_DIR/notified"
STUB
    printf '#!/bin/bash\necho pve\n' > "$WORK/bin/hostname"
    chmod +x "$WORK/bin/"*
    export STUB_DIR="$WORK" PATH="$WORK/bin:$PATH" STUB_GUESTS="$GUESTS_JSON" TEMPLATE_DIR="$WORK/tpl"
    unset IGNORE_VMIDS EXCLUDE_POOLS NOTIFY STUB_PVESH_FAIL
}
cleanup_stub() { rm -rf "$WORK"; }
notified() { cat "$STUB_DIR/notified" 2>/dev/null; }

Describe 'backup-scope-guard.sh'
    BeforeEach 'setup_stub'
    AfterEach 'cleanup_stub'

    It 'is OK and silent when the job lists exactly the production guests'
        export STUB_JOBS='[{"id":"nightly","enabled":1,"vmid":"100,101,199"}]'
        When run bash "$SCRIPT"
        The status should equal 0
        The output should include 'OK 3 guests backed up'
        The path "$WORK/notified" should not be exist
    End

    It 'errors and notifies when the job selects a ci-pool guest'
        export STUB_JOBS='[{"id":"nightly","enabled":1,"vmid":"100,101,199,9020"}]'
        When run bash "$SCRIPT"
        The status should equal 1
        The output should include 'ERROR job nightly selects'
        The output should include '9020 (ci-builder)'
        The result of function notified should start with 'error|'
        The path "$WORK/tpl/backup-scope-guard-subject.txt.hbs" should be file
    End

    It 'errors on a template outside the ci pool'
        export STUB_JOBS='[{"id":"nightly","enabled":1,"vmid":"100,101,199,9500"}]'
        When run bash "$SCRIPT"
        The status should equal 1
        The output should include '9500 (stray-tpl)'
    End

    It 'errors on an all=1 job that does not exclude the CI guests'
        export STUB_JOBS='[{"id":"everything","enabled":1,"all":1,"exclude":"9001"}]'
        When run bash "$SCRIPT"
        The status should equal 1
        The output should include '9020 (ci-builder)'
        The output should not include '9001 (tpl-x86)'
    End

    It 'accepts an all=1 job that excludes every CI and template guest'
        export STUB_JOBS='[{"id":"everything","enabled":1,"all":1,"exclude":"9001,9020,9500"}]'
        When run bash "$SCRIPT"
        The status should equal 0
        The output should include 'OK 3 guests backed up'
    End

    It 'ignores disabled jobs'
        export STUB_JOBS='[{"id":"old","enabled":0,"vmid":"9020"},{"id":"nightly","enabled":1,"vmid":"100,101,199"}]'
        When run bash "$SCRIPT"
        The status should equal 0
        The output should include 'OK'
    End

    It 'warns (exit 0) when a production guest is in no job'
        export STUB_JOBS='[{"id":"nightly","enabled":1,"vmid":"100,101"}]'
        When run bash "$SCRIPT"
        The status should equal 0
        The output should include 'WARNING not in any backup job: 199 (gui)'
        The result of function notified should start with 'warning|'
    End

    It 'does not warn about IGNORE_VMIDS'
        export STUB_JOBS='[{"id":"nightly","enabled":1,"vmid":"100,101"}]'
        export IGNORE_VMIDS="199"
        When run bash "$SCRIPT"
        The status should equal 0
        The output should include 'OK'
        The path "$WORK/notified" should not be exist
    End

    It 'only prints with NOTIFY=0'
        export STUB_JOBS='[{"id":"nightly","enabled":1,"vmid":"9020"}]'
        export NOTIFY=0
        When run bash "$SCRIPT"
        The status should equal 1
        The output should include 'ERROR'
        The path "$WORK/notified" should not be exist
    End

    It 'exits 2 when the job list cannot be read'
        export STUB_JOBS='[]' STUB_PVESH_FAIL=1
        When run bash "$SCRIPT"
        The status should equal 2
        The output should include 'cannot read /cluster/backup'
    End
End
