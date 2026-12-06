#!/bin/bash
# =============================================================================
# ci/spec/push_ci_secrets_spec.sh — unit tests for ci/push-ci-secrets.sh
#
# ssh is replaced by a PATH stub that logs argv and captures stdin per call.
# No VM or network needed. Run locally (spec_helper only needs a config.env to exist):
#   SCRIPTS_DIR=$(mktemp -d); : > $SCRIPTS_DIR/config.env; shellspec --shell bash ci/spec/push_ci_secrets_spec.sh
# =============================================================================

SCRIPT="$PWD/ci/push-ci-secrets.sh"
RCLONE_SECRET='[gdrive]
type = drive
token = {"access_token":"RCLONE-SECRET-TOKEN-123"}
'
RESTIC_SECRET='restic-secret-pw-ABC'
ENCRYPT_SECRET='encrypt-secret-pw-XYZ'

setup_stub() {
    WORK="$(mktemp -d)"
    mkdir -p "$WORK/bin"
    cat > "$WORK/bin/ssh" <<'STUB'
#!/bin/bash
n=$(( $(cat "$STUB_DIR/count" 2>/dev/null || echo 0) + 1 ))
echo "$n" > "$STUB_DIR/count"
printf '%s\n' "$*" >> "$STUB_DIR/argv.log"
cat > "$STUB_DIR/stdin.$n"
STUB
    chmod +x "$WORK/bin/ssh"
    export STUB_DIR="$WORK"
    export PATH="$WORK/bin:$PATH"
    printf '%s' "$RCLONE_SECRET" > "$WORK/rclone.conf"
    : > "$WORK/empty.conf"
    export CI_RCLONE_CONF="$WORK/rclone.conf"
    export CI_RESTIC_PW="$RESTIC_SECRET"
    export CI_ENCRYPT_PW="$ENCRYPT_SECRET"
    unset SSH_OPTS
}
cleanup_stub() { rm -rf "$WORK"; }

ssh_calls() { cat "$WORK/count" 2>/dev/null || echo 0; }
# index of the call whose argv line mentions the given remote path
call_for() { grep -n -F -- "$1" "$WORK/argv.log" | head -1 | cut -d: -f1; }
no_secret_in_argv() {
    ! grep -q -e 'RCLONE-SECRET-TOKEN' -e "$RESTIC_SECRET" -e "$ENCRYPT_SECRET" "$WORK/argv.log"
}
stdin_equals() { # <call-index> <expected>
    [ "$(cat "$WORK/stdin.$1"; printf x)" = "$2x" ]
}

Describe 'push-ci-secrets.sh'
    BeforeEach 'setup_stub'
    AfterEach 'cleanup_stub'

    It 'exits 2 naming the variable when CI_RESTIC_PW is unset, without calling ssh'
        unset CI_RESTIC_PW
        When run script "$SCRIPT" root@target
        The status should eq 2
        The stderr should include 'CI_RESTIC_PW'
        The result of function ssh_calls should eq 0
    End

    It 'exits 2 when CI_RCLONE_CONF points to an empty file, without calling ssh'
        export CI_RCLONE_CONF="$WORK/empty.conf"
        When run script "$SCRIPT" root@target
        The status should eq 2
        The stderr should include 'CI_RCLONE_CONF'
        The result of function ssh_calls should eq 0
    End

    It 'exits 2 when the target argument is missing'
        When run script "$SCRIPT"
        The status should eq 2
        The stderr should include 'Usage'
        The result of function ssh_calls should eq 0
    End

    Describe 'with all inputs set'
        run_ok() { "$SCRIPT" root@target; }

        It 'succeeds and keeps every secret out of ssh argv'
            When call run_ok
            The status should be success
            The result of function no_secret_in_argv should be successful
        End

        It 'writes each secret verbatim via stdin to the expected remote file with umask 077'
            run_and_check() {
                "$SCRIPT" root@target >/dev/null || return 1
                local i f
                for f in /root/.config/rclone/rclone.conf \
                         /etc/resticprofile/restic-password \
                         /etc/resticprofile/config-encrypt-password; do
                    i="$(call_for "> $f")"
                    [ -n "$i" ] || { echo "no write call for $f"; return 1; }
                    sed -n "${i}p" "$WORK/argv.log" | grep -q 'umask 077' || { echo "no umask for $f"; return 1; }
                    case "$f" in
                        *rclone.conf)  stdin_equals "$i" "$RCLONE_SECRET"  || { echo "bad content $f"; return 1; } ;;
                        *restic-password) stdin_equals "$i" "$RESTIC_SECRET" || { echo "bad content $f"; return 1; } ;;
                        *config-encrypt-password) stdin_equals "$i" "$ENCRYPT_SECRET" || { echo "bad content $f"; return 1; } ;;
                    esac
                done
                # mkdir (1) + three writes at most
                [ "$(ssh_calls)" -le 4 ] || { echo "too many ssh calls: $(ssh_calls)"; return 1; }
                echo OK
            }
            When call run_and_check
            The output should eq 'OK'
        End

        It 'passes SSH_OPTS (word-split) to every ssh call'
            run_with_opts() {
                export SSH_OPTS='-o BatchMode=yes -i /tmp/key'
                "$SCRIPT" root@target >/dev/null || return 1
                [ "$(grep -c -F -- '-o BatchMode=yes -i /tmp/key root@target' "$WORK/argv.log")" = "$(ssh_calls)" ] && echo OK
            }
            When call run_with_opts
            The output should eq 'OK'
        End
    End
End
