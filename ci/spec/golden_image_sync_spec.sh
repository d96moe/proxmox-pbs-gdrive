#!/bin/bash
# =============================================================================
# ci/spec/golden_image_sync_spec.sh — unit tests for golden-image-sync.sh
#
# rclone is replaced by a PATH stub that logs every call and serves fake
# listings from environment variables. No network or Google account needed.
# Run locally (spec_helper only needs a config.env to exist):
#   SCRIPTS_DIR=$(mktemp -d); : > $SCRIPTS_DIR/config.env; shellspec --shell bash ci/spec/golden_image_sync_spec.sh
# =============================================================================

SCRIPT="$PWD/golden-image-sync.sh"

setup_stub() {
    WORK="$(mktemp -d)"
    mkdir -p "$WORK/bin"
    cat > "$WORK/bin/rclone" <<'STUB'
#!/bin/bash
printf '%s\n' "$*" >> "$STUB_DIR/calls.log"
case "$1" in
    lsf)
        if [[ "$*" == *"--include VERIFIED"* ]]; then
            for d in $STUB_VERIFIED; do
                [[ "$*" == *"/$d/"* || "$*" == *"/$d" ]] && echo VERIFIED
            done
            exit 0
        fi
        if [[ "$*" == *"src:"* ]]; then list="$STUB_SRC_DIRS"; else list="$STUB_DST_DIRS"; fi
        for d in $list; do echo "$d/"; done
        # a finished copy shows up in the destination listing
        [[ "$*" == *"dst:"* ]] && cat "$STUB_DIR/copied" 2>/dev/null | sed 's:$:/:'
        exit 0
        ;;
    copy) basename "${@: -1}" >> "$STUB_DIR/copied"; exit 0 ;;
    check) [ "${STUB_CHECK_FAIL:-0}" = 1 ] && exit 1; exit 0 ;;
    *) exit 0 ;;
esac
STUB
    chmod +x "$WORK/bin/rclone"
    export STUB_DIR="$WORK"
    export PATH="$WORK/bin:$PATH"
    export SRC_REMOTE="src:golden"
    export DST_REMOTE="dst:golden"
    unset KEEP
    export STUB_SRC_DIRS="" STUB_DST_DIRS="" STUB_VERIFIED="" STUB_CHECK_FAIL=0
}
cleanup_stub() { rm -rf "$WORK"; }
calls()   { cat "$WORK/calls.log" 2>/dev/null || true; }
has_call() { calls | grep -q -- "$1"; }
n_calls() { calls | grep -c "^$1 " || true; }

Describe 'golden-image-sync.sh'
    BeforeEach 'setup_stub'
    AfterEach 'cleanup_stub'

    It 'copies nothing when the only CI dir has no VERIFIED marker'
        export STUB_SRC_DIRS="2026-12-01_aaaaaaa"
        When run script "$SCRIPT"
        The status should equal 0
        The output should include 'no verified'
        Assert [ "$(n_calls copy)" = 0 ]
    End

    It 'falls back to an older verified dir when the newest is unverified'
        export STUB_SRC_DIRS="2026-11-24_aaaaaaa 2026-12-01_bbbbbbb"
        export STUB_VERIFIED="2026-11-24_aaaaaaa"
        When run script "$SCRIPT"
        The status should equal 0
        The output should include '2026-11-24_aaaaaaa'
        Assert has_call '^copy .*src:golden/2026-11-24_aaaaaaa dst:golden/2026-11-24_aaaaaaa'
    End

    It 'does nothing when the newest verified dir is already on the destination'
        export STUB_SRC_DIRS="2026-12-01_bbbbbbb"
        export STUB_VERIFIED="2026-12-01_bbbbbbb"
        export STUB_DST_DIRS="2026-12-01_bbbbbbb"
        When run script "$SCRIPT"
        The status should equal 0
        The output should include 'already'
        Assert [ "$(n_calls copy)" = 0 ]
        Assert [ "$(n_calls purge)" = 0 ]
    End

    It 'copies, checks, then prunes the destination to the newest 3'
        export STUB_SRC_DIRS="2026-12-08_eeeeeee"
        export STUB_VERIFIED="2026-12-08_eeeeeee"
        export STUB_DST_DIRS="2026-11-17_aaaaaaa 2026-11-24_bbbbbbb 2026-12-01_ccccccc"
        When run script "$SCRIPT"
        The status should equal 0
        The output should include 'copied'
        Assert has_call '^copy .*src:golden/2026-12-08_eeeeeee dst:golden/2026-12-08_eeeeeee'
        Assert has_call '^check src:golden/2026-12-08_eeeeeee dst:golden/2026-12-08_eeeeeee'
        Assert [ "$(n_calls purge)" = 1 ]
        Assert has_call '^purge dst:golden/2026-11-17_aaaaaaa$'
    End

    It 'honours KEEP'
        export KEEP=1
        export STUB_SRC_DIRS="2026-12-08_eeeeeee"
        export STUB_VERIFIED="2026-12-08_eeeeeee"
        export STUB_DST_DIRS="2026-12-01_ccccccc"
        When run script "$SCRIPT"
        The status should equal 0
        The output should include 'copied'
        Assert has_call '^purge dst:golden/2026-12-01_ccccccc$'
    End

    It 'fails without pruning when rclone check fails'
        export STUB_SRC_DIRS="2026-12-08_eeeeeee"
        export STUB_VERIFIED="2026-12-08_eeeeeee"
        export STUB_DST_DIRS="2026-11-10_aaaaaaa 2026-11-17_bbbbbbb 2026-11-24_ccccccc 2026-12-01_ddddddd"
        export STUB_CHECK_FAIL=1
        When run script "$SCRIPT"
        The status should equal 1
        The output should include 'ERROR'
        Assert [ "$(n_calls purge)" = 0 ]
    End
End
