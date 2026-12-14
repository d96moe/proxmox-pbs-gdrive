#!/bin/bash
# =============================================================================
# ci/spec/pve_update_spec.sh: unit tests for the pure helpers in pve-update.sh
#
# The script is sourced (its main only runs when executed), so the parsers of
# 'apt-get -s full-upgrade' output and the apt-sources check run against
# fixtures. No PVE host, no apt, no root needed.
# Run locally (spec_helper only needs a config.env to exist):
#   SCRIPTS_DIR=$(mktemp -d); : > $SCRIPTS_DIR/config.env; shellspec --shell bash ci/spec/pve_update_spec.sh
# =============================================================================

Include ./pve-update.sh

SIM_HOME='Inst corosync [3.1.10-pve3] (3.2.0-pve1 Proxmox Debian Repository:stable [amd64])
Inst pve-manager [9.2.21] (9.3.1 Proxmox Debian Repository:stable [all]) [libpve-notify-perl:amd64 ]
Inst proxmox-kernel-7.0.14-33-pve-signed (7.0.14-33 Proxmox Debian Repository:stable [amd64])
Inst proxmox-kernel-7.0 [7.0.14-23] (7.0.14-33 Proxmox Debian Repository:stable [all])
Inst libfoo [1.0] (1.1 Debian:13.8/stable [amd64])
Conf corosync (3.2.0-pve1 Proxmox Debian Repository:stable [amd64])'

SIM_NO_REBOOT='Inst libfoo [1.0] (1.1 Debian:13.8/stable [amd64])
Inst pve-manager [9.2.21] (9.3.1 Proxmox Debian Repository:stable [all])'

SIM_REMOVES_CORE='Inst libfoo [1.0] (1.1 Debian:13.8/stable [amd64])
Remv proxmox-ve [9.0.0]
Remv old-lib [2.0]'

SIM_PI='Inst linux-image-rpi-2712 [1:6.12.62-1+rpt1] (1:6.18.65-1+rpt1 Raspberry Pi:stable [arm64])
Inst zfsutils-linux [2.3.4-pve1] (2.4.4-1~bpo13+0~rpt1 Raspberry Pi:stable [arm64])
Inst libfoo [1.0] (1.1 Debian:13.8/stable [arm64])'

fixture() { F="$(mktemp)"; printf '%s\n' "$1" > "$F"; echo "$F"; }

Describe 'sim_summary'
    It 'counts upgrades, new installs and removals'
        f=$(fixture "$SIM_HOME")
        When call sim_summary "$f"
        The output should equal '4 1 0'
    End
    It 'counts removals'
        f=$(fixture "$SIM_REMOVES_CORE")
        When call sim_summary "$f"
        The output should equal '1 0 2'
    End
End

Describe 'sim_core_removals'
    It 'reports a core package that would be removed'
        f=$(fixture "$SIM_REMOVES_CORE")
        When call sim_core_removals "$f"
        The output should equal 'proxmox-ve'
    End
    It 'is empty when nothing core is removed'
        f=$(fixture "$SIM_HOME")
        When call sim_core_removals "$f"
        The output should equal ''
    End
End

Describe 'sim_key_changes'
    It 'shows core and kernel changes with old and new versions'
        f=$(fixture "$SIM_HOME")
        When call sim_key_changes "$f"
        The output should include 'pve-manager 9.2.21 -> 9.3.1'
        The output should include 'proxmox-kernel-7.0.14-33-pve-signed (new) -> 7.0.14-33'
        The output should not include 'libfoo'
        The output should not include 'corosync'
    End
End

Describe 'sim_needs_reboot'
    It 'is true when a kernel changes'
        f=$(fixture "$SIM_HOME")
        When call sim_needs_reboot "$f"
        The status should be success
    End
    It 'is false for userspace-only updates'
        f=$(fixture "$SIM_NO_REBOOT")
        When call sim_needs_reboot "$f"
        The status should be failure
    End
End

Describe 'sim_pi_risky'
    It 'lists Pi kernel and ZFS changes'
        f=$(fixture "$SIM_PI")
        When call sim_pi_risky "$f"
        The line 1 of output should equal 'linux-image-rpi-2712'
        The line 2 of output should equal 'zfsutils-linux'
        The lines of output should equal 2
    End
End

Describe 'running_ids'
    It 'reads running VMs (column 3) and CTs (column 2) from qm/pct list output'
        f=$(fixture '      VMID NAME                 STATUS     MEM(MB)    BOOTDISK(GB) PID
       100 Windows11            running    16384            128.00 1234
      9031 ci-untrusted         running    2048              20.00 2345
      9001 restore-test-ci      stopped    4096              32.00 0
VMID       Status     Lock         Name
105        running                 openwebui
104        stopped                 pve-scripts-local')
        When call running_ids "$f"
        The output should equal '100
9031
105'
    End
End

Describe 'stdin_has'
    # Regression 2026-12-14: `journalctl | grep -q` failed under pipefail
    # (SIGPIPE in the producer) although the line was there.
    big_match() { set -o pipefail; { echo 'restic VM backup complete'; seq 1 300000; } | stdin_has 'backup complete'; }
    big_miss()  { set -o pipefail; seq 1 300000 | stdin_has 'backup complete'; }
    It 'finds an early match in a large stream under pipefail'
        When call big_match
        The status should be success
    End
    It 'fails when the pattern is absent'
        When call big_miss
        The status should be failure
    End
End

Describe 'foreign_suites'
    setup_apt() {
        APT_DIR="$(mktemp -d)"; mkdir -p "$APT_DIR/sources.list.d"
        OS_RELEASE="$APT_DIR/os-release"; echo 'VERSION_CODENAME=trixie' > "$OS_RELEASE"
        cat > "$APT_DIR/sources.list" <<'EOF'
# deb http://old.example/debian bookworm main
deb http://deb.debian.org/debian trixie main
deb [signed-by=/k.gpg] https://pkgs.example.com/stable/debian trixie main
EOF
        echo 'deb http://download.example.com/repo stable main' > "$APT_DIR/sources.list.d/thirdparty.list"
        cat > "$APT_DIR/sources.list.d/debian.sources" <<'EOF'
Types: deb
URIs: http://deb.debian.org/debian/
Suites: trixie trixie-updates
Components: main

Types: deb
URIs: http://security.debian.org/debian-security/
Suites: trixie-security
Components: main
EOF
        cat > "$APT_DIR/sources.list.d/disabled.sources" <<'EOF'
Enabled: no
Types: deb
URIs: https://example.com/old
Suites: bookworm
Components: main
EOF
        export APT_DIR OS_RELEASE
    }
    BeforeEach 'setup_apt'

    It 'is empty when every entry matches the release'
        When call foreign_suites
        The output should equal ''
    End
    It 'flags a bookworm .list entry on trixie'
        echo 'deb http://mirror.example/debian bookworm main' > "$APT_DIR/sources.list.d/mixed.list"
        When call foreign_suites
        The output should equal 'mixed.list: bookworm'
    End
    It 'flags an enabled bookworm deb822 stanza'
        printf 'Types: deb\nURIs: http://x\nSuites: bookworm\nComponents: main\n' > "$APT_DIR/sources.list.d/port.sources"
        When call foreign_suites
        The output should equal 'port.sources: bookworm'
    End
End
