# CI & Testing

## Contents

- [Overview](#overview)
- [How It Works](#how-it-works)
- [Test Infrastructure](#test-infrastructure)
- [What ShellSpec Tests Verify](#what-shellspec-tests-verify)
- [Jenkins Setup](#jenkins-setup)
- [Credentials and Secrets](#credentials-and-secrets)
- [Running ShellSpec Locally](#running-shellspec-locally)

---

Jenkins pipelines automatically verify the scripts end-to-end on real Proxmox VMs, and keep the CI templates themselves refreshed weekly.

---

## Overview

| Pipeline | Jenkins job | Jenkinsfile | Schedule | What it tests |
|---|---|---|---|---|
| Template refresh (x86) | `proxmox-ci-template-refresh` | `ci/Jenkinsfile.template-refresh` | Sundays ~03:00 | Builds the 9001 image offline on the CI builder (current Debian stable + Proxmox VE) and publishes it through the PVE API token |
| Template refresh (ARM64) | `proxmox-ci-template-refresh-arm64` | `ci/Jenkinsfile.template-refresh-arm64` | Sundays ~04:00 | Builds the 9002 image offline on the CI builder (vanilla current Debian stable arm64 cloud image) and publishes it through the PVE API token |
| Dependency check (ARM64, L2) | `proxmox-ci-arm64-deps` | `ci/Jenkinsfile.arm64-deps` | Nightly ~02:00 | Simulates installing pxvirt PVE + pipbs PBS in an arm64 chroot of the latest Pi OS (~2 min). Green = latest of both installs together, yellow = only the PBS fallback works, red = PVE does not resolve |
| Golden image (ARM64, Pi 5) | `proxmox-ci-golden-image-arm64` | `ci/Jenkinsfile.golden-image-arm64` | Saturdays ~06:00 | Builds the generic golden DR image (Pi OS Lite + official PVE + pipbs PBS + tools), leak-gates it, runs the full arm64 DR on a test copy (template 9004) and publishes it to `gdrive:bu/golden-image/` only if that passes |
| Template refresh (ARM64, Pi OS) | `proxmox-ci-template-refresh-arm64-pios` | `ci/Jenkinsfile.template-refresh-arm64-pios` | Sundays ~05:00 | Rebuilds VM 9003 from the latest Raspberry Pi OS Lite arm64 (boot layer swapped), smoke-boots a throwaway clone, then publishes it as the template through the PVE API token |
| Scenario A | `proxmox-ci-backup` | `ci/Jenkinsfile.shellspec` | Nightly ~21:00 | Install + PBS backup + GDrive backup |
| Scenario B (DR) | `proxmox-ci-dr` | `ci/Jenkinsfile.shellspec-dr` | Sundays ~21:00 | Full DR restore from GDrive |
| Scenario A (ARM64) | `proxmox-ci-backup-arm64` | `ci/Jenkinsfile.shellspec-arm64` | Nightly ~22:00 | Same as A, emulated arm64 on x86_64 host |
| Scenario B (ARM64) | `proxmox-ci-dr-arm64` | `ci/Jenkinsfile.shellspec-dr-arm64` | Sundays ~23:00 | Full DR restore, emulated arm64 on x86_64 host |

Scenario B depends on Scenario A having run at least once (needs a restic snapshot and config tarball on Google Drive).

The two template-refresh jobs exist so the CI template VMs (9001/9002) don't silently drift further behind current Debian every week — they destroy and rebuild the template from a fresh cloud image each run, before any other job that day clones it. The two refreshes are independent of each other (the arm64 template's cloud-init SSH key comes from the Jenkins controller's key file, not from VM 9001). Both templates are built offline on the CI builder (`ci/build-x86-image.sh`, `ci/build-arm64-image.sh`) and published through the least-privilege PVE API token (`ci/Jenkinsfile.template-refresh`, `ci/Jenkinsfile.template-refresh-arm64`). `restore-1-install.sh`'s own `apt_get dist-upgrade` during restore stays in place regardless — it's what makes a genuine disaster recovery (no template at all) work, and is a harmless no-op against an already-fresh template.

Side benefit: since the same-day CI runs (install, backup, DR restore) exercise this freshly-updated OS/package set before any real production host gets manually `apt upgrade`d, a weekly CI failure here is an early warning that a pending upstream Debian/Proxmox package update breaks something — a canary, ahead of applying that same update in prod. This happens at two layers: the refresh job itself tests a clean `apt-get install proxmox-ve` against the latest OS image, and the same-day downstream jobs test the full `restore-1-install.sh` install flow against that same fresh image — so either a plain package install or this repo's own install logic breaking on the latest packages gets caught here first.

---

## How It Works

Each pipeline follows the same pattern:

1. **Jenkins drives the scripts** — runs `restore-1-install.sh`, creates test LXCs, triggers backups, runs restore scripts. Full console output visible in the build log.
2. **ShellSpec verifies end state** — after all scripts complete, ShellSpec runs and checks that the expected end state is present (tools installed, PBS active, snapshots in GDrive, LXC restored and running).

This separation is intentional: Jenkins shows you everything that happened; ShellSpec tells you whether it ended up in the right state.

---

## Test Infrastructure

Both pipelines follow the same pattern: Jenkins clones a fresh VM from a template, runs the scripts against it via SSH, then destroys it after the build. Every build starts from a clean slate.

```
Physical x86_64 host (PVE)
    ├── Jenkins host              — Jenkins agent (runs pipelines)
    ├── VM (clone of 9001)   — x86_64 PVE node under test, fresh each build
    │                              ├── PVE pre-installed in template
    │                              ├── PBS installed by restore-1-install.sh
    │                              ├── test LXC created and backed up
    │                              └── destroyed after build
    └── VM (clone of 9003)   — arm64 PVE node under test (Pi OS), fresh each build
                                   ├── vanilla Debian arm64 (no PVE in template)
                                   ├── run 1: restore-1-install.sh detects no PVE → installs pxvirt, reboots
                                   ├── run 2: restore-1-install.sh installs pipbs, rclone, restic
                                   ├── test LXC created and backed up
                                   └── destroyed after build
```

Jenkins accesses both VMs via **SSH** — there is no `pct exec` involved.

### x86_64

Clones template 9001 (Debian Bookworm x86_64, PVE pre-installed). The scripts run against a real `pvesh` / `pct` environment, not a mock.

### arm64: Fully emulated ARM64 VM on x86_64 host

Clones template 9003 by default (latest Raspberry Pi OS Lite arm64, the real Pi 5 base OS, no PVE); `TEMPLATE_ID=9002` runs against the vanilla Debian Trixie baseline instead. Runs under **full QEMU ARM64 emulation — no KVM acceleration**. No Pi 5 or separate arm64 hardware needed.

PVE is **installed by the script** during the CI run (`restore-1-install.sh` Step 0 installs pxvirt and reboots) — this tests the full arm64 install path from scratch.

Full QEMU emulation means arm64 pipelines run **3–5× slower** than x86_64.

Since every arm64 run installs the *latest* pxvirt and pipbs packages, these jobs are also the early warning for drift between the two community repos. Example: on 2026-11-19, pipbs PBS 4.2.11-1 could only be installed by removing `proxmox-ve`, so `pve-apt-hook` aborted the "Install tools" stage. `restore-1-install.sh` now dry-runs the PBS install. If no pipbs version keeps PVE, it installs the self-hosted fallback debs (see the main README).

The "Install tools" stage then reads `/root/.pbs-arm64-fallback` on the CI VM:
- **No marker:** green.
- **Marker present:** **UNSTABLE**.
- **Marker present for more than 30 days** (since `PBS_ARM64_FALLBACK_SINCE`): **FAILURE**. Then check pxvirt and pipbs, and either bump the fallback or drop it.
- **Exception until 2027-05-31:** the fallback is accepted and the build stays **green** (a log line only). On 2026-12-21 pxvirt was still at `proxmox-ve` 9.0.0 and no pipbs version up to 4.2.15-1 co-installs with it. The real fix is the planned pxvirt → official PVE arm64 migration (spring 2027). After that date the rules above apply again.

| Node | Role | Access method |
|---|---|---|
| Jenkins host | Jenkins agent, pipeline executor | — |
| VM (clone of 9001) | x86_64 PVE node under test | SSH |
| VM (clone of 9003) | arm64 PVE node under test (QEMU-emulated, Pi OS) | SSH |

---

## What ShellSpec Tests Verify

### Scenario A (`ci/spec/scenario_a_spec.sh`)

After the full install + backup pipeline:

- `proxmox-backup-server` is installed and the package is marked `install ok installed`
- `restic`, `rclone`, `resticprofile` are on PATH
- `proxmox-backup` systemd service is `active`
- PBS datastore is mounted at `/mnt/pbs`
- At least one ct/100 snapshot exists in PBS storage
- At least one restic snapshot exists in the Google Drive repository
- At least one config tarball (`pve-config-*.tar.gz`) exists on Google Drive

### Scenario B (`ci/spec/scenario_b_spec.sh`)

After the full DR restore pipeline:

- `pve-cluster` service is `active` (config.db was restored correctly)
- `pct config 100` returns output including `hostname` (LXC 100 is visible in PVE config)
- rclone can reach Google Drive (credentials restored from config tar)
- PBS storage (`pbs-ci`) exists in PVE
- At least one ct/100 snapshot is visible via `proxmox-backup-client`
- `pct status 100` returns `running` (LXC was restored from PBS and started)
- **Host extras** come back: Scenario A runs `ci/setup-extras-fixture.sh` before the config backup. That builds an nginx reverse proxy on `:8081` in front of a helper service, removes nginx's default site, persists a NAT rule for TEST-NET-2 (`198.51.100.0/24`) with iptables-persistent, and adds a sysctl drop-in (`log_martians=1`). The matching `EXTRA_*` values are in `config_ci*.env`. After the DR the spec checks:
  - both packages are installed
  - `curl :8081` returns the helper's marker
  - `sites-enabled/default` is **absent**, which shows the paths were restored after the package install
  - the NAT rule is loaded
  - the sysctl value is applied
  - all three services are enabled

  A DR job therefore needs a Scenario A run *with the fixture* before it, on the same arch.

*Gotcha:* the DR jobs' "Stage local config tar" step used to pick `pve-config-*.tar.gz`. That matched a stale **unencrypted** `pve-config-2026-03-27.tar.gz` left over from before encryption was introduced; the tarball prune only handles `.enc` files. So until 2026-11-22 every DR run restored a March `config.db`, and never exercised the decryption path in restore-2. The new host-extras specs caught it (#62/#63/#69). The step now takes the newest `.tar.gz.enc` and fails if it is more than 2 days old.

### Restore pairing (`ci/spec/restore_pair_spec.sh`)

The DR jobs also run this unit spec for `lib/restore-pair.sh`, the date pairing that `restore-2-auth.sh` uses to restore a config tarball and a restic snapshot from the **same** day. It covers:
- the normal case
- a night where restic failed (the newest tarball has no snapshot)
- a night where the config backup failed
- an old pair that is still the newest possible one
- no pair at all (must fail)
- a forced `RESTORE_DATE`
- choosing the newest snapshot of the day

**End to end (`ci/spec/restore_pairing_e2e_spec.sh`)** runs in a stage before the real DR. `restore-2-auth.sh` runs with `RESTORE_PLAN_ONLY=1`. It does real GDrive downloads, real decryption, real extraction with pve-cluster restarts, and a real restic snapshot list, then stops before PBS is touched, so each scenario takes seconds.

`ci/pairing-fixture.sh` builds scratch folders `<config folder>_pairtest_{normal,newer,old}` from the newest real tarball D0. The "newer" folder adds a re-packed copy dated D0+1 with markers.

The scenarios:
- Path B, normal night
- the newest tarball has no snapshot: it switches back to D0. `profiles.yaml` must keep the newest tarball's marker (credentials kept), and `config.env` must lose its marker (config from D0)
- no pair, CI: refuses
- `RESTORE_DATE`, valid and without a snapshot
- Path A: normal, and a date without a snapshot
- Path A with `RESTORE_DATE` different from the local tarball
- interactive `mismatch`, and any other answer, which aborts
- no password file: the password is read from stdin, and a wrong one fails cleanly

A failing scenario fails the build, but the full DR still runs (`catchError`). The scratch folders are purged after the stage, in `post`, and again at the start of the next setup.

The full DR run then exercises the normal Path A end to end. Its log shows `=== Restore pair: config <date> + restic snapshot <id> ===`.

### Cleanup: stale restic locks

Each Scenario A job ends with `restic unlock` followed by `forget --keep-last 1 --prune` on its GDrive CI repo. If that fails, the build is marked **UNSTABLE**. It used to end in `|| true`. A run that was aborted on 2026-09-14 left a lock in the arm64 repo. A stale non-exclusive lock doesn't block backup or restore, so every job stayed green, but every prune failed. By 2026-11-21 the repo had 73 snapshots and 3 GiB that should have been pruned. `unlock` without `--remove-all` only removes locks restic itself considers stale: a dead PID on the same host, or a lock not refreshed for 30 minutes. A running restic refreshes its lock every 5 minutes, so it is never affected, even though the cleanup in `post {}` runs after the Jenkins lock is released. One caveat: every arm64 CI VM is called `arm64-ci`, and every x86 one shares a hostname too. restic would therefore treat a live lock from *another* CI VM as stale if that PID doesn't exist locally. That is safe only because a job runs restic exclusively inside its locked `Run` stage. While one job's cleanup runs, the next job can at most be cloning and booting its VM. Keep `unlock` out of anywhere that can overlap another job's `Run`. The production `backup-restic-vms.sh` runs the same `unlock` before its nightly forget.

---

## Jenkins Setup

### Prerequisites

**Infrastructure:**
- Jenkins running (for example in a container on the PVE host)
- Jenkins Pipeline plugin installed
- The x86_64 PVE host must have template VM 9001 — run the `proxmox-ci-template-refresh` job once to create it (see *Template 9001* below)
- The x86_64 PVE host must have template VM 9002 — run the `proxmox-ci-template-refresh-arm64` job once to create it (see *Template 9002* below). No Pi 5 or separate arm64 hardware needed.
- Host prerequisite for all arm64 templates (one-time host setup, not done by any job): the arm64 UEFI firmware must be installed on the PVE host (`apt-get install ovmf`) and `AAVMF_CODE.fd` / `AAVMF_VARS.fd` from `/usr/share/AAVMF/` symlinked into `/usr/share/pve-edk2-firmware/`.

**Adapt IPs to your network:**

The Jenkinsfiles and setup scripts contain IPs specific to this setup. Change them to match your environment before running:

| Variable | Where | Default (this repo) | What to set |
|---|---|---|---|
| `VM_IP` | x86 / arm64 consumer Jenkinsfiles | taken from `CI_X86_TEMPLATE_IP` / `CI_ARM64_TEMPLATE_IP` | No literal IP in the repo |
| `PVE_API_URL`, `PVE_NODE` | Jenkins global environment | (set in Jenkins, not in the repo) | PVE API endpoint + node name for `pve-api` |
| `CI_BUILDER_HOST` | Jenkins global environment (template-refresh jobs, `ci/Jenkinsfile.arm64-deps`, golden-image job) | (set in Jenkins, not in the repo) | The CI builder VM |
| `CI_X86_TEMPLATE_IP` / `CI_GATEWAY` | Jenkins global environment (read by `ci/Jenkinsfile.template-refresh`, passed to `ci/build-x86-image.sh` as `VM_IP` / `GATEWAY`) | (set in Jenkins, not in the repo) | Same IP + your gateway |
| `CI_ARM64_TEMPLATE_IP` / `CI_GATEWAY` | Jenkins global environment (read by `ci/Jenkinsfile.template-refresh-arm64`, `ci/Jenkinsfile.template-refresh-arm64-pios` and `ci/Jenkinsfile.golden-image-arm64`, which pass them to the template's cloud-init `ipconfig0`, `ci/verify-arm64-pios-template.sh` and `ci/build-pios-disk.sh` as `VM_IP` / `GATEWAY`; `ci/build-pios-disk.sh` and `ci/config_ci_arm64.env` have no IP defaults and fail when the values are missing) | (set in Jenkins, not in the repo) | Free IP for the arm64 CI VM + your gateway |

**Consumer jobs use the PVE API, not root SSH.** The six jobs that clone a test VM (`ci/Jenkinsfile.shellspec`, `shellspec-dr`, `dr-test`, `restore-test` on x86; `shellspec-arm64`, `shellspec-dr-arm64` on arm64) run on the `built-in` agent and drive the PVE host only through `pve-api` (clone `--full`, resize, start, stop, destroy) with the least-privilege token credential `pve-ci-token`. `pve-api` comes from the private CI tooling repo, checked out into `tools/proxmox-ci`. Everything else (installing PVE/PBS, `pct`, `pvesh`, restic) runs over ssh **inside the cloned CI VM**, which is a nested PVE. Test VMs have a **fixed VMID per lock**: **9150** for the x86 jobs (lock `ci-vm-x86`) and **9160** for the arm64 jobs (lock `ci-vm-arm64`), clear of the template staging IDs 9101-9104. Before cloning, `ci/pve-vm-guard.sh heal` destroys a stale VM left on that ID by an aborted run, but only if it is not a template and has the expected name (`restore-ci` / `restore-ci-arm64`); otherwise the build fails. `post { always }` runs the same guard in `cleanup` mode, which tolerates an absent VM and never fails the build. Required Jenkins global environment variables: `PVE_API_URL`, `PVE_NODE`, and `CI_X86_TEMPLATE_IP` or `CI_ARM64_TEMPLATE_IP` (arm64 jobs also `CI_GATEWAY`); each job checks them in a preflight stage.

The test VMs are **created by Jenkins** from these templates at the start of each build and destroyed afterwards. No persistent test node to maintain.

**Network.** Consider putting CI guests (test VMs, builder, Jenkins) on an isolated network, so a broken or hostile build cannot reach the rest of your LAN. Adapt the bridge and IPs in the setup scripts and Jenkinsfiles to your environment. Templates and the builder are created with `cpuunits 50`, so CI yields CPU to other guests under contention.

**Jenkins credentials** (configure in Jenkins → Manage Credentials):
- One SSH key pair is used for everything — SSHing into the CI builder and the cloned test VMs (the PVE host itself is driven through the API token, not ssh). `ci/Jenkinsfile.template-refresh-arm64` sets the public key as the template's cloud-init `sshkeys` through the API (the arm64 template never boots during its own build, so cloud-init gets a genuine first run on every clone). `ci/build-x86-image.sh` and `ci/verify-x86-template.sh` instead bake the key into a real `/root/.ssh/authorized_keys` file directly, after installing proxmox-ve — cloud-init's own key injection is unreliable there (pve-cluster turns that path into a symlink into `/etc/pve`, which is never mounted on these single-node clones, so a cloud-init-injected key silently stops working; see the commit history around 2026-08-24 for the full chain of x86 template network/auth fixes if this needs revisiting).

  **Step 1** — Generate the key on the Jenkins host (where Jenkins runs):
  ```bash
  pct exec 200 -- sudo -u jenkins ssh-keygen -t ed25519 -f /var/lib/jenkins/.ssh/id_ed25519 -N ""
  ```

  **Step 2** — Add the private key to Jenkins via the web UI: Manage Jenkins → Credentials → Add Credential → *SSH Username with private key* → paste the contents of `/var/lib/jenkins/.ssh/id_ed25519` from on the Jenkins host.

  **Step 3** — Before running the template setup scripts on the PVE host, make the public key available there:
  ```bash
  mkdir -p /root/.ssh
  pct exec 200 -- cat /var/lib/jenkins/.ssh/id_ed25519.pub > /root/.ssh/jenkins_ci.pub
  ```
  The x86 template no longer needs this file: `ci/Jenkinsfile.template-refresh` hands the public key to `ci/build-x86-image.sh` on the builder (and sets it as the template's cloud-init `sshkeys` through the API). The arm64 refresh job reads the same key file on the Jenkins controller (`/var/lib/jenkins/.ssh/id_ed25519.pub`), so it no longer depends on template 9001 or on the x86 refresh running first.

**CI config files (`ci/config_ci.env`, `ci/config_ci_arm64.env`):**

These must be filled in before the pipelines can run. Key variables to set:

| Variable | Description |
|---|---|
| `PBS_PARTITION` | Dedicated PBS partition on the test node |
| `PBS_USER_PASSWORD` | Password for the PBS backup user |
| `RESTICPROFILE_GDRIVE_REMOTE` | rclone remote name configured on the test node |
| `RESTICPROFILE_GDRIVE_PATH` | Google Drive path for the CI restic repo (use a separate path from production!) |
| `GDRIVE_CONFIG_FOLDER` | Google Drive folder for CI config tarballs |
| `PVE_PBS_STORAGE_ID` | PVE storage ID for PBS (e.g. `pbs-ci`) |

> ⚠️ Use a separate Google Drive path for CI (`ci-restore-test` by convention) — not the same path as your production backups. CI runs `restic forget` and could prune production snapshots if paths overlap.

### Job Configuration

For each pipeline, set the **Script Path** in the Jenkins job to the Jenkinsfile in `ci/`:

| Job | Script Path |
|---|---|
| proxmox-ci-template-refresh | `ci/Jenkinsfile.template-refresh` |
| proxmox-ci-template-refresh-arm64 | `ci/Jenkinsfile.template-refresh-arm64` |
| proxmox-ci-backup | `ci/Jenkinsfile.shellspec` |
| proxmox-ci-dr | `ci/Jenkinsfile.shellspec-dr` |
| proxmox-ci-backup-arm64 | `ci/Jenkinsfile.shellspec-arm64` |
| proxmox-ci-dr-arm64 | `ci/Jenkinsfile.shellspec-dr-arm64` |

The two template-refresh jobs need no `ci/config_ci*.env` setup and don't clone a test VM — the template jobs (x86, arm64 Debian, arm64 Pi OS) build on the builder and publish through the PVE API (no ssh to the PVE host, see *Template 9001*), and so does the golden-image job for its test template 9004. The only prerequisite is that the SSH key from Step 2/3 above is already working.

### Where things run

Each machine has one role. Keep it that way:

| Machine | Role | Never |
|---|---|---|
| **Jenkins** | Orchestration only: runs the pipelines and streams artifacts between machines | Dev tooling or image work on the Jenkins host itself |
| **CI builder VM** (VM 9020, `ci-builder`) | All disk-image work: downloading OS images, loop-mounting, swapping boot layers, writing seed files, arm64 `qemu-user` chroots | — (it is disposable, so any tool may be installed here) |
| **PVE host** | VM operations through the PVE API token only (`pve-api`): import a finished disk, clone, start, stop, template, destroy. Test and debug VMs are fine | Loop-mounting or modifying images, running build scripts by hand, installing packages |

The builder is **persistent and always on** (`onboot=1`), so using it is just an `ssh`. It is also **disposable**: nothing on it is precious, and it can be destroyed and recreated at any time:

```bash
# on the Jenkins controller (or any host with the PVE API token file), via pve-api only:
PVE_API_URL=<pve api url> PVE_NODE=<node> PVE_TOKEN_FILE=<token file> PVE_CA=<ca file> \
  VM_ID=9021 VM_IP=<free CI IP> GATEWAY=<CI gateway> \
  EXTRA_PUBKEYS="$(cat ~/.ssh/id_ed25519.pub)" bash ci/setup-builder-vm.sh
# from any machine with SSH access to it:
ssh root@<builder> bash -s < ci/provision-builder.sh
```

`setup-builder-vm.sh` needs no root on the PVE host: it downloads and verifies the Debian 13 cloud image, uploads it as an import volume on storage `ci`, creates the VM in pool `ci` and deletes the import volume again. `VM_IP` and `GATEWAY` are required (no defaults); `VM_ID` defaults to 9020, `FORCE=1` destroys and recreates an existing VM. The Jenkins public key comes from `JENKINS_PUBKEY_FILE` (default `/var/lib/jenkins/.ssh/id_ed25519.pub`). `PVE_API_BIN` overrides the `pve-api` path (default `tools/proxmox-ci/pve-api/pve-api`).

**The builder is not backed up. It is replaced every month by `ci/Jenkinsfile.builder-rebuild`** (job `trusted/proxmox-ci-builder-rebuild`, 1st of the month, 01:xx UTC):

1. It builds a staging builder (`VM_ID=9021`, `VM_NAME=ci-builder-staging`, global env var `CI_BUILDER_STAGING_IP`) and provisions it. It smoke-tests it with a real offline `ci/build-x86-image.sh`; nothing is published. A failure stops the job here, and the running builder is untouched.
2. With `SWAP=true` (the default) it `FORCE`-recreates 9020 with the same IP and the same MAC, provisions it and checks the tool set. This runs under the lock `ci-builder` plus `ci-vm-x86`, `ci-vm-arm64` and `ci-vm-gui`. Every job that works on the builder holds one of these, so nothing runs during the swap of about 15 min.
3. The `authorized_keys` of the old builder (besides Jenkins' key) are carried over.
4. After a swap the image cache `/srv/ci-build/cache` is empty. The job starts `proxmox-ci-template-refresh-arm64-pios` (without waiting), which downloads the Pi OS image again; the arm64 dependency check and the golden image need it.
5. `post` always destroys the staging VM, and only after checking its name.

`SWAP=false` only tests the rebuild. `setup-builder-vm.sh` refuses to `FORCE`-destroy a VM whose name does not start with `ci-builder`, or a template. **Builder lost:** run the job, since the swap creates 9020 when it does not exist.

`provision-builder.sh` is idempotent: re-run it to bring the tool set up to date. Other repos' jobs depend on it too: `sshpass` is there for pve-fail2ban-notify's live trigger, which uses the builder as the attacker host (its #13 failed after a swap to a builder without it). The rebuild's tool check includes `sshpass`.

The x86 template verify (`ci/verify-x86-template.sh`) waits up to 120 s for `pve-cluster`: cloud-init is disabled in the image, so ssh answers about 10 s after power-on, before `pve-cluster` has started. If the service stays down it prints the hostname, `/etc/hosts` and the `pve-cluster` journal before failing.

All template images are built on the builder (9001 `ci/build-x86-image.sh`, 9002 `ci/build-arm64-image.sh`, 9003 and the golden test copy 9004 `ci/build-pios-disk.sh`) and published through the PVE API with a least-privilege token (the private CI tooling repo's `pve-api` + `publish-template.sh`, run on the Jenkins controller, no ssh to the PVE host). The arm64 templates are created as clones of aarch64 shell VMs (9040 for 9002, 9041 for 9003/9004) because the token cannot set `arch`.

### arm64 dependency check (L2)

`ci/check-arm64-deps.sh` runs nightly on the CI builder VM through `proxmox-ci-arm64-deps`. It answers in about two minutes what a fully emulated DR run needs 30 to find: can the *current* pxvirt PVE and pipbs PBS still be installed together on the *current* Raspberry Pi OS?

- **Root filesystem:** the latest Pi OS Lite image from the builder cache, the same one template 9003 is built from. It is mounted read-only, with a throw-away tmpfs overlay on top, so nothing is ever written to the image.
- **Execution:** an arm64 chroot via `qemu-user` (binfmt). It boots no VM and takes no `ci-vm-arm64` lock.
- **Repositories:** added through `lib/arm64-repos.sh`, the same file `restore-1-install.sh` sources. The check cannot drift from what a real install uses.
- **What it runs:** apt only *simulates*:
  1. `dist-upgrade`;
  2. installing PVE;
  3. installing PVE together with the latest pipbs PBS;
  4. if step 3 conflicts, installing PVE together with the self-hosted fallback debs.
  A simulation fails if it does not resolve, or if it would remove a PVE package.
- **Result:** green when the latest of both install together, **UNSTABLE** when only the PBS fallback works, red otherwise.

The job runs this for **both** PVE sources, pxvirt and official, and its result is the worse of the two; the build description shows both. The first runs on 2026-11-21 gave pxvirt yellow (PBS fallback needed) and official green: official ships `proxmox-mail-forward` 1.1.0, so the latest pipbs PBS installs with no fallback.

It would have flagged the 2026-11 pipbs 4.2.11-1 clash (`Breaks: proxmox-mail-forward (<< 1.1.0)`, while pxvirt ships 1.0.2) the same night it appeared. apt's own solver output in the log names the conflicting packages.

### VM Templates

Both pipeline families clone a fresh VM from a template for each build and destroy it afterwards. Two templates are needed on the x86_64 PVE host:

| Template ID | Name | Used by | Base OS | PVE pre-installed | Script |
|---|---|---|---|---|---|
| 9001 | `restore-test-ci` | x86_64 pipelines | Debian stable x86_64 | Yes | `ci/build-x86-image.sh` (builder, offline) + `publish-template.sh` via the PVE API |
| 9002 | `arm64-restore-ci` | arm64 pipelines (default) | Debian Trixie arm64 | No (installed by CI) | `ci/build-arm64-image.sh` (builder, offline) + `publish-template.sh` via the PVE API |
| 9003 | `arm64-pios-restore-ci` | arm64 pipelines (**default**) | **Latest Raspberry Pi OS Lite arm64** (boot layer swapped) | No (installed by CI) | `ci/build-pios-disk.sh` (builder) + `publish-template.sh` via the PVE API, smoke test `ci/verify-arm64-pios-template.sh` |

**Why the difference?** x86_64 PVE installs cleanly from official repos so it's baked into the template. For arm64, installing pxvirt (the community ARM64 PVE port) is exactly what we want to test, so the template starts as plain Debian and `restore-1-install.sh` Step 0 installs pxvirt during the CI run.

Neither template has PBS pre-installed — `restore-1-install.sh` installs it as part of every test run.

**Template 9001 (x86_64):** built weekly by `proxmox-ci-template-refresh` (`ci/Jenkinsfile.template-refresh`); run the job once to create it.

1. On the **builder**, `ci/build-x86-image.sh` (offline, libguestfs, no PVE access) downloads the current Debian stable genericcloud image, verifies its checksum, resizes it to 16 GB and installs Proxmox VE into it with `virt-customize`. No VM is booted; the result is a compressed qcow2 (about 3 GB).
2. Jenkins streams that file into its workspace and calls `publish-template.sh` (private CI tooling repo, checked out into `tools/proxmox-ci`) with the API token only: upload as an import volume, create a staging VM (VMID 9101) with the OS disk imported from it and a 4 GB PBS data disk, boot it, run `ci/verify-x86-template.sh` (ssh, `pvesh get /version`, key and cloud-init seal), shut it down, then replace 9001 with a full clone of the staging VM and convert that to a template. If anything fails before that swap, the old 9001 is untouched.

*Gotcha (same as the golden image and arm64 #307):* cloud-init is disabled in the x86 image (`/etc/cloud/cloud-init.disabled`, SSH host keys generated at build). PVE's cloud-init user-data sets `manage_etc_hosts`, which re-renders `/etc/hosts` with `127.0.1.1 <hostname>` on every boot. pmxcfs refuses that, pve-cluster never starts and the boot hangs on pve-sdn-commit (template-refresh #38/#39). The rule is the one `restore-1-install.sh` follows: once PVE is installed, PVE owns hostname, hosts and network. With cloud-init off, DNS is configured as a systemd-resolved drop-in. A static `/etc/resolv.conf` written during the build does not stick, because `virt-customize` restores the guest's original file (the resolved stub symlink). Without the drop-in, clones had no DNS (proxmox-ci-backup #296). The verify step now requires DNS and `apt-get update` before it publishes.

Site values (API URL, node, builder, template IP and gateway) are Jenkins global environment variables, not repo files: `PVE_API_URL`, `PVE_NODE`, `CI_BUILDER_HOST`, `CI_X86_TEMPLATE_IP`, `CI_GATEWAY`. The credential `pve-ci-token` is the API token file.

A purge-destroy of the old 9001 also removes its VMID from any backup job; the token cannot re-add it. The template is rebuilt weekly, so it does not need a backup.

The OS disk is `scsi0` and the PBS data disk is `scsi1`. Never address them as `/dev/sda` / `/dev/sdb`: the kernel doesn't guarantee sdX order between the two, and on 2026-11-01 `scsi1` came up as `sda`. That broke the template refresh (grub-pc was preseeded to install onto the empty data disk) and the backup pipeline (it tried to format the OS disk). The offline build now skips the grub boot-sector step entirely (the cloud image already has one); `config_ci.env` and the pipelines' *Prepare disk* stage resolve them through `/dev/disk/by-id/scsi-0QEMU_QEMU_HARDDISK_drive-scsi0` / `...-drive-scsi1` instead. The arm64 config already detects the data disk dynamically.

**Template 9002 (arm64):** built weekly by `proxmox-ci-template-refresh-arm64` (`ci/Jenkinsfile.template-refresh-arm64`, Sundays ~04:00); run the job once to create it.

1. On the **builder**, `ci/build-arm64-image.sh` resolves the current Debian stable codename, downloads the `genericcloud-arm64-daily` image, verifies it against the directory's `SHA512SUMS` and resizes it to 32 GB. The image stays vanilla (no `virt-customize`, never booted), so cloud-init gets a genuine first run on every clone.
2. Jenkins streams the file into its workspace and calls `publish-template.sh --from-shell 9040 --no-boot`: upload as an import volume, full-clone the aarch64 shell VM 9040 as staging VM 9102, import the disk, set the cloud-init drive (must be `scsi` on arm64/virt, there is no IDE bus), user, IP, nameserver and the Jenkins public key through the API, then replace 9002 with a full clone of staging and convert it to a template. Nothing is booted.

Site values are Jenkins global environment variables: `PVE_API_URL`, `PVE_NODE`, `CI_BUILDER_HOST`, `CI_ARM64_TEMPLATE_IP`, `CI_GATEWAY`; the credential `pve-ci-token` is the API token file. The arm64 UEFI firmware on the PVE host is a one-time host prerequisite (see *Prerequisites*). No Pi 5 or separate arm64 hardware required.

**Template 9003 (arm64, Raspberry Pi OS):** built weekly by `proxmox-ci-template-refresh-arm64-pios` (`ci/Jenkinsfile.template-refresh-arm64-pios`, Sundays ~05:00, after 9002).

*Why it exists.* The real Pi 5 runs Raspberry Pi OS, not plain Debian. Pi OS has its own apt repo (`archive.raspberrypi.com`), whose packages win over Debian's, and different defaults (cloud-init NoCloud seed in `/boot/firmware`, netplan + NetworkManager instead of ifupdown). Template 9002 tests none of that. A real disaster recovery starts from the *latest* Pi OS Lite image, so that is what 9003 is built from, every week.

*What is swapped, and only that.* The Pi kernel has no virtio or generic PCI host support, so it cannot see a disk or NIC on QEMU `virt`. `ci/build-pios-disk.sh` keeps the Pi OS image as it is: userland, apt sources, partition layout and the Pi kernels themselves. It adds only these:
- Debian's arm64 **cloud** kernel, initrd and modules. This is the same kernel 9002 runs PVE/PBS/LXC on.
- A standalone GRUB EFI binary on the FAT partition that boots that kernel.
- The NoCloud seed files, written the way Raspberry Pi Imager writes them.

The disk is built on the **CI builder VM** (see *Where things run*). Jenkins streams the finished qcow2 into its workspace and `publish-template.sh --from-shell 9041 --smoke-vmid 9198` imports it through the PVE API token (no ssh to the PVE host).

*Gotcha:* the seed sets `manage_etc_hosts: true`, so cloud-init rewrites `/etc/hosts` on every boot. Once PVE is installed that breaks the next reboot: pmxcfs can't resolve the node name, `/etc/pve` stays empty, and root's `authorized_keys`, a symlink into `/etc/pve/priv/`, points nowhere. SSH then answers `Permission denied (publickey)` (backup-arm64 #307). A real Pi flashed with Raspberry Pi Imager has the same seed, so this was a real DR bug. The "Fix pve-cluster" stage used to patch `/etc/hosts` itself and so hid it. Build #309 confirmed it was not a network problem: after the reboot, the same MAC and the same host key answered on the CI IP, and they refused the key. It also showed that a `manage_etc_hosts: false` drop-in in `cloud.cfg.d` is not enough, because the seed's user-data overrides it.

The fix is in the product, not in CI. When `restore-1-install.sh` installs PVE, it maps the node name to `PVE_IP` in `/etc/hosts` and disables cloud-init completely (`/etc/cloud/cloud-init.disabled`). From then on PVE is the only thing that manages hostname, hosts and network. `migrate-arm64-pxvirt-to-official.sh` refuses to run if the node name doesn't resolve to a local IP that survives a reboot. On the cabin Pi, the entry lives in cloud-init's hosts template, which counts.

The CI stages no longer repair anything. After each reboot they only check that pve-cluster comes up, without restarting it. To keep a broken host diagnosable, CI adds one piece of instrumentation: a second `authorized_keys` outside `/etc/pve` (`/etc/ssh/ci_authorized_keys`). If the bug comes back, Jenkins can still log in and print `/etc/hosts` and the pve-cluster journal, instead of seeing a VM that looks gone.

*Gotcha:* Pi OS renders netplan through **NetworkManager**, which does not support `match: driver:`. With a driver match, cloud-init's whole init-local stage crashes and neither the IP nor the SSH key is applied; the VM silently falls back to DHCP. The seed therefore names the NIC explicitly (`enp0s18`, which follows from the VM's PCI layout).

*Gotcha 2:* Pi OS keeps its swap file on a **loop device** (`rpi-swap`), and `lsblk` lists `loop0` first. The old "first disk that isn't the root disk" detection picked that 2 GB swap loop as the PBS data disk. The arm64 pipelines and `config_ci_arm64.env` now resolve the data disk through its stable name `/dev/disk/by-id/scsi-0QEMU_QEMU_HARDDISK_drive-scsi1`, like x86 does. `restore-1-install.sh` also refuses loop, zram and optical devices, active swap, and a partition without a filesystem UUID. The real configs (`config_rpi5.env`, `config_x86_standard.env`) name their partition explicitly and were never affected.

In test-automation terms this is a virtual-ECU **L3** setup: production base software with only the hardware-specific boot layer abstracted. The boot chain (Pi firmware, Pi kernel, RP1 NIC, NVMe boot) is not covered and needs a manual test on real hardware.

*Smoke test before templating.* The job boots a throwaway clone (VM 9198) and checks that it reached a Pi OS userland, that the swapped kernel is running, the Pi apt source is present, cloud-init finished, network/DNS/apt work and `/boot/firmware` is mounted. Only then does it run `qm template 9003`, so a broken image never becomes the template.

*PVE source.* Both arm64 pipelines also take `PVE_ARM64_SOURCE`:
- `pxvirt` (default) is the community port the cabin runs today.
- `official` is Proxmox's own arm64 build, PVE 9.2+.

PBS comes from pipbs either way, because there is no official PBS arm64 build. On the official source, `proxmox-ve` pulls in `proxmox-default-kernel`. A Pi keeps booting its own rpi kernel regardless: Pi OS's `z50-raspi-firmware` kernel and initramfs hooks only copy `*-rpi-*` kernels to `/boot/firmware`, and they skip any other kernel with "Unsupported kernel version".

*Upgrade path.* With `MIGRATE_TO_OFFICIAL=true` (requires `PVE_ARM64_SOURCE=pxvirt`), the arm64 backup pipeline tests the cabin's migration:
1. Install with pxvirt.
2. Reproduce the cabin's `proxmox-widget-toolkit` hold and guest autostart.
3. Create the test LXC and back it up.
4. Run `migrate-arm64-pxvirt-to-official.sh` as a dry run, and fail if `/etc/apt` changes at all.
5. Run it with `--apply`, then reboot.
6. Run Scenario A plus `ci/spec/migration_spec.sh`. That spec checks PVE 9.2+, no lierfang source, the official repo, no held proxmox packages, the newest PBS (no fallback), `/etc/network/interfaces` unchanged, pve-cluster active, the pre-migration PBS backups still listed, and LXC 100 running.

*Using it.* Both arm64 pipelines take a `TEMPLATE_ID` build parameter. `9003` is the default since 2026-11-21 and is used by the scheduled runs; the first full Pi OS DR run passed 7/7. `9002` is the Debian comparison baseline. Its weekly refresh keeps running until 9003 has proven stable, then it can be retired.

### Golden image (`proxmox-ci-golden-image-arm64`, Saturdays ~06:00 UTC)

`ci/Jenkinsfile.golden-image-arm64` builds the **generic** golden DR image for a Pi 5 and publishes it only if a full DR on it passes:

1. **Build** (`ci/build-golden-image.sh`, on the builder):
   - Start from the latest Pi OS Lite. Its own Pi boot chain stays untouched; the build checks that `cmdline.txt` and `config.txt` are unchanged.
   - In a qemu-user chroot, install official PVE + pipbs PBS + restic/rclone/resticprofile, using the same repo code as `restore-1-install.sh` (`lib/arm64-repos.sh`). ZFS DKMS is prebuilt if `proxmox-ve` pulls it in. Only the DR part of the repo goes to `/opt/proxmox-pbs-gdrive`, not `ci/`: the CI files name this lab's own Jenkins/builder/PVE addresses, which the leak gate rightly rejected in run #1. The example IPs in `config_rpi5.env` and the README use the RFC 5737 documentation range.
   - The chroot runs in its own UTS namespace with hostname `raspberrypi`, so no package records the builder's name.
   - Generalize: remove SSH host keys, `/root/.ssh`, `machine-id`, PVE/PBS keys, pmxcfs data, cloud-init state, logs and history.
2. **Leak gate** (`ci/golden-leak-gate.sh`) fails the build on any of:
   - forbidden files: host keys, `.ssh` contents, PVE/PBS keys, `config.db`, `config.env`, rclone/restic secrets, cloud-init instances, a non-empty `machine-id`
   - forbidden content in `etc`, `root`, `home`, `opt`, `srv`, `usr/local`, `var/lib` or `boot`: private keys, SSH public keys, OAuth/API tokens, non-comment private IPs, the builder's hostname/IPs
   - credentials in the boot seed

   It was tested locally against a clean and a deliberately dirty fixture: no false positives, and all 10 planted leaks caught.
3. **Test copy → template 9004:** `ci/build-pios-disk.sh` runs with `BASE_IMG=golden.img SKIP_PREP=1 OUT_NAME=golden-test TEMPLATE_ID=9004`. It applies the same boot-layer swap and CI seed as 9003, to a copy only. The job then imports it as 9004 with `publish-template.sh --from-shell 9041 --no-boot` (PVE API token, staging VM 9104; the test template is never booted during the build).
4. **Full DR** = `proxmox-ci-dr-arm64` with `TEMPLATE_ID=9004 PVE_ARM64_SOURCE=official`, and it must be SUCCESS. `restore-1` takes the golden path: PVE is preinstalled, so it configures the node only. Then restore-2/3, the pairing scenarios and Scenario B run.
5. **Publish** (`ci/publish-golden-image.sh`, on the builder) writes `golden-<date>.img.xz`, `rootfs-`/`bootfs-<date>.tar.zst`, `golden.env` and `SHA256SUMS` to `gdrive:bu/golden-image/<date>_<commit>/`. It verifies the upload with `rclone check`, then writes an empty `VERIFIED` marker as the very last file, and only then prunes the CI account to the newest 1 folder (a failed check leaves no marker and prunes nothing). The remote `gdrive` on the builder is the separate CI Google account: Jenkins pipes the credential `ci-rclone-conf` to the builder over SSH stdin (no secret on the Groovy command line) and deletes the file in `post`.

**golden-image-sync (host side, not CI).** `golden-image-sync.timer` on the PVE host (daily 08:00) runs `golden-image-sync.sh`. It copies the newest `VERIFIED` folder from the CI account (read-only remote `gdrive-ci-ro`) to the owner's Drive (remote `gdrive`), checks the copy with `rclone check`, and prunes the destination to the newest 3 only after that passes. If the newest folder is already on the destination it does nothing. It is unit-tested by `ci/spec/golden_image_sync_spec.sh` with a stubbed `rclone`. DR note: the host `rclone.conf` must contain `gdrive-ci-ro`.

**backup-scope-guard (host side, not CI).** `backup-scope-guard.timer` (daily 01:30) runs `backup-scope-guard.sh`. It reports an error if a vzdump job selects a template or a `ci`-pool guest, and a warning if another guest is in no job, through the PVE notification system. CI guests are therefore never backed up: they are rebuilt by these jobs. It is unit-tested by `ci/spec/backup_scope_guard_spec.sh` with stubbed `pvesh`/`perl` (10 examples).

**pve-update (host side, not CI).** `pve-update.sh` is run by hand on the PVE host to update it (see the main README, *Updating the host*). Its pure helpers (parsing `apt-get -s full-upgrade` output, the foreign-suite check of the apt sources) are unit-tested by `ci/spec/pve_update_spec.sh` against fixtures (14 examples). `stdin_has` replaces `producer | grep -q` in its checks: under `pipefail` an early `grep -q` match kills the producer with SIGPIPE and the check reports a false FAIL (seen 2026-12-14 on the restic check); a spec example reproduces it. What the DR jobs prove is the precondition for its `--dr-verified` flag: the newest packages install from scratch and the backups restore onto them. They do not test an in-place upgrade or real hardware.

`ci/publish-golden-image.sh` itself is not unit-tested: it needs loop devices, mounts and a built image, so only the real Jenkins run covers it.

*Gotcha (cloud-init deadlock on first boot):* on the golden image's first boot cloud-init writes `127.0.1.1 <host>` to `/etc/hosts`. pmxcfs refuses a loopback node address, so pve-cluster fails, and pve-firewall-commit / pve-sdn-commit wait for it forever. multi-user.target never completes, and cloud-final is ordered after it. An unbounded `cloud-init status --wait` at the top of `restore-1-install.sh` therefore hung run #8 for 3.5 h, before Step 0 could fix `/etc/hosts`. The wait is now bounded at 10 min. It also stops as soon as cloud-config is done, pve-cluster has failed, and cloud-final is still only queued. Then Step 0 fixes hosts, disables cloud-init and reboots.

*Gotcha (loop partitions):* `losetup -P` can return before `/dev/loopNpX` exists, especially when the loop device was detached a moment earlier and is reused. Run #7 (2026-11-28) failed with "no partition with /boot/vmlinuz-*" even though the Debian image was fine: step 3 reused `loop0` 10 s after step 1 released it. Every image script (`build-golden-image.sh`, `build-pios-disk.sh`, `check-arm64-deps.sh`, `publish-golden-image.sh`) now calls `loop_parts <loop>` right after `losetup`. It runs `udevadm settle` and waits up to 30 s until every partition the kernel lists in `/sys/block` has its block node, and otherwise fails with an explicit error. The helper is inlined in each script, because `build-pios-disk.sh` also runs via `bash -s` and cannot source `lib/`.

Not covered by QEMU: the Pi's own boot chain on real hardware (firmware, EEPROM, rpi kernel). That is the spring hardware test.

---

## Credentials and Secrets

| What | Where it lives | How CI gets it |
|---|---|---|
| rclone OAuth token (`rclone.conf`, remote `gdrive`) | Jenkins credential `ci-rclone-conf` (secret file), for a separate CI Google account. The remote has `use_trash = false`: CI deletes a lot (restic prune, cleanup), and Drive's trash counts against the 15 GiB quota for 30 days | `ci/push-ci-secrets.sh` pipes it over SSH stdin to the CI VM during the `Copy credentials` stage (the golden image job pipes only the rclone.conf to the builder) |
| restic repository password | Jenkins credential `ci-restic-password` (secret text), CI-only | Same script, over SSH stdin |
| config tarball encryption password | Jenkins credential `ci-config-encrypt-password` (secret text), CI-only | Same script, over SSH stdin |
| PBS user password | `ci/config_ci.env` (placeholder value only) | Read from config file on the CI VM |
| SSH private key | Inside Jenkins host at `/var/lib/jenkins/.ssh/id_ed25519` | Jenkins credential store — never in git |

CI jobs use a separate CI Google account and CI-only restic/encrypt passwords. No production secret is copied into CI VMs. Secrets are never passed on a command line or echoed, and the Jenkinsfiles call the script with single-quoted `sh` so Groovy does not interpolate them.

`config.env` (the real working config with actual passwords) is excluded via `.gitignore` and has never been committed. The files in `ci/config_ci.env` and `ci/config_ci_arm64.env` contain only placeholder values — no real passwords or tokens.

The CI rclone OAuth token gives access only to the CI Google account's Drive and never touches the repository: Jenkins injects it at build time and streams it over SSH stdin to the CI VM, where it exists only for the duration of the build.

---

## Running ShellSpec Locally

Install ShellSpec on the PVE node:
```bash
bash <(curl -fsSL https://git.io/shellspec) --yes
```

Copy the CI config and run:
```bash
cp ci/config_ci.env config.env
shellspec --shell bash --format documentation ci/spec/scenario_a_spec.sh
shellspec --shell bash --format documentation ci/spec/scenario_b_spec.sh
```

> Note: tests query live system state — they only pass if the corresponding pipeline has already run and completed successfully.
