# puddle

Unattended Ubuntu 26.04 ZFS-on-root install with **mirrored pools** and a
**minimal flat dataset layout**.

The stock guided-ZFS install gives you a single-disk vdev and this:

```
rpool/ROOT/ubuntu_x1kp2w          rpool/ROOT/ubuntu_x1kp2w/var/lib/apt
rpool/ROOT/ubuntu_x1kp2w/var      rpool/USERDATA/home_h3k9d1
rpool/ROOT/ubuntu_x1kp2w/srv      bpool/BOOT/ubuntu_x1kp2w   ... (~20 datasets)
```

This project gives you:

```
NAME          MOUNTPOINT
bpool         -              (2-way mirror)
bpool/boot    /boot
rpool         -              (2-way mirror, encrypted, LUKS keystore for clevis)
rpool/root    /
```

One dataset per pool. No nesting, no zsys UUID litter (zsys is dead
anyway; nothing in 26.04 needs that layout).

<!--
There is also `--flat` (the pool root datasets ARE the filesystems, zero
child datasets): the ZFS side of it works — pools were created, encrypted
and populated on real hardware — but `update-grub` (Ubuntu's
`/etc/grub.d/10_linux_zfs` generator, ~1000 lines of `set -e` shell
that's only CI-tested against the nested layout) failed during curthooks
on first contact, which aborts the install before late-commands can
patch around it. Treat `--flat` as experimental until that's root-caused.
-->

## How it works

Everything is driven through subiquity's
**autoinstall** with an explicit curtin `storage.config`; the same
mechanism the GUI uses internally:

1. Both disks get identical GPT: ESP (1G) + bpool partition (2G, configurable) + rpool
   partition (rest).
2. `zpool` storage actions build **flat** bpool/rpool on **disk 1 only**
   (curtin's `zpool create` cannot express a mirror — a multi-vdev list
   silently makes a *stripe*; verified in `curtin/block/zfs.py`).
3. `late-commands` run `zpool attach -w` for each pool onto disk 2's
   partitions. An attached vdev becomes a first-class `mirror-0`,
   indistinguishable from a create-time mirror. Resilvering a fresh
   install takes seconds. They then refresh the target's `zpool.cache`,
   `zfs-list.cache`, `hostid` and `bootfs`, and rebuild the initramfs so
   it matches the final pool shape.
4. Both ESPs are marked `grub_device: true` so Ubuntu's grub-multi-install
   maintains both on package updates; only the first is fstab-mounted at
   `/boot/efi`.
5. Identity (user/password hash) and the ZFS keystore passphrase are
   supplied in the config; zero prompts.

<!--
### Facts verified from source (subiquity & curtin @ mid-2026 main)

* A zpool with `canmount: 'on'` + `mountpoint: /` **is accepted as the
  rootfs** — `MountlikeNames = ("mount", "zpool", "zfs")` and
  `is_root_mounted()` in `subiquity/models/storage.py`. Subiquity even
  ships a CI-tested flat-pool example: `examples/ai-zfs-efi-simple.yaml`.
* Curtin injects hostile defaults that must be cancelled explicitly:
  `version: 28` in pool properties (breaks encryption and grub2 feature
  sets) and `canmount: off` in fs properties (breaks pool-root-as-rootfs).
  We null/override both, exactly like subiquity's own guided code does.
* bpool's GRUB-readable feature whitelist is copied verbatim from
  `subiquity/common/storage/manipulator.py` (`zfs_boot_features`,
  `default_features: false`).
* Encryption uses curtin's `encryption_style: luks_keystore`: rpool root
  is natively encrypted with a random 32-byte `system.key` stored inside
  a LUKS2-formatted zvol `rpool/keystore`; your passphrase is the LUKS
  passphrase. That LUKS volume is the **clevis binding point**. (Yes,
  the keystore zvol is the one child dataset on rpool — it's the price
  of the Ubuntu unlock flow and clevis compatibility.)
* The `zpool set cachefile=` + `zfs-list.cache` ZED dance in
  late-commands is required to avoid boot-time mount breakage
  (LP: #1993318) — lifted from subiquity's example and done *after* the
  attach so the caches describe the mirrors.
-->

## Usage

```sh
./generate.sh \
    --disk1 /dev/disk/by-id/nvme-FOO --disk2 /dev/disk/by-id/nvme-BAR \
    --user marton --password '...' --zfs-passphrase '...' \
    --hostname mybox
```

Produces `out/user-data`, `out/meta-data`, and a NoCloud CIDATA seed ISO
(`out/seed.iso`, or wherever `--iso PATH` points). The ISO is built with
the first available of `cloud-localds`, `xorriso`, `genisoimage`,
`mkisofs` — or, on Windows (Git Bash), natively via PowerShell's IMAPI2
COM API, so no extra tooling is needed anywhere. Only `user-data` and
`meta-data` are staged into the image, never stray files from `out/`.
A FAT32 USB stick labeled `CIDATA` containing the two files works
instead of the seed ISO too. Either way the seed **contains the ZFS
passphrase**; wipe it after installing. Or better yet, use a throwaway
password and ZFS passphrase in the config, then `passwd` / `sudo cryptsetup luksChangeKey /dev/zvol/rpool/keystore`
after the OS is up and running.

### Disk selection

Subiquity matches a disk action's `path:` by **exact string equality
against the probed kernel node** (`/dev/nvme0n1`, `/dev/sda` — see
`apply_autoinstall_config` in `subiquity/models/storage.py`). A
`/dev/disk/by-id/...` symlink in `path:` therefore fails with
`... matched no disk`, before anything is written. The generator handles
this: give `--disk1/--disk2` any of

* a kernel path (`/dev/nvme0n1`) → emitted as `path:` (fine for VMs;
  fragile on hardware where enumeration order can shift),
* a `model_serial`-style by-id name
  (`/dev/disk/by-id/nvme-Samsung_SSD_980_PRO_1TB_S5GX...`) → converted to
  a `match: {serial: '*<ID_SERIAL>*'}` glob (**recommended**),
* a `/dev/disk/by-path/...` name → `match: {id_path: ...}`,
* a bare serial string → serial glob.

`wwn-`/`nvme-eui.` links are rejected: subiquity has no wwn matcher.
List valid names from the live environment with `ls -l /dev/disk/by-id/`
or `lsblk -o NAME,MODEL,SERIAL`.

The `zpool attach` late-commands don't depend on disk paths either: they
look up disk 2's partitions in curtin's device map
(`/var/log/installer/device-map.json`, storage action id → kernel node)
and attach them by a `/dev/disk/by-id/` link to that node.

Then boot the **Ubuntu 26.04 Desktop or live-server ISO** with the seed
attached as a second CD/USB, press `e` at GRUB, append the word
`autoinstall` to the `linux` line, and boot. It wipes both disks and runs
to completion with no interaction, ending in a reboot.

### Desktop vs. server ISO

Same `user-data` for both, but the installers differ in ways that matter:

* **Partitioning engine.** Subiquity takes its storage version from the
  kernel command line (`subiquity-storage-version=`, default 1), not from
  `storage: version: 2` in the autoinstall. The desktop installer runs
  v2; the server ISO runs curtin's **v1** partitioner, which silently
  ignores `partition_name` — so the GPT names (`PDL-ESP-A` …) only exist
  on desktop installs, and nothing may rely on `/dev/disk/by-partlabel/`.
* **ZFS userspace.** It isn't in the server live environment; curtin
  installs `zfsutils-linux` there on demand. Live env and target then
  each generate their own `/etc/hostid`, so late-commands copy the live
  one (the one the pools were created under) into the target.
* **Initramfs.** Curthooks builds it before late-commands, i.e. before
  the mirror attach and the final `zpool.cache` copy, so late-commands
  rebuild it (`dracut -f --regenerate-all`; `update-initramfs` on
  initramfs-tools systems).

### Clock skew and the empty GRUB menu

Symptom: after an `update-grub` the boot menu only has "UEFI Firmware
Settings". Cause: Ubuntu's `/etc/grub.d/10_linux_zfs` uses the **stdout
of `mount`** as a directory path, and `mount` prints *"(hint) your fstab
has been modified, but systemd still uses the old version"* to stdout
whenever `/etc/fstab` is newer than systemd's last unit load **and stderr
is a terminal** (util-linux `systemd_hint()`). The path turns into
garbage, no kernels are found, the menu comes out empty. So any
*interactive* `update-grub` / `apt` run breaks the menu if either:

* `/etc/fstab` was edited without `systemctl daemon-reload`, or
* `/etc/fstab` is dated in the future — the install ran with the clock
  ahead (e.g. a BIOS clock set to a UTC+8 local time at the factory) and
  NTP corrected it afterwards. `daemon-reload` can't clear this one until
  the real clock passes fstab's mtime.

puddle handles both:

* an early-command gives the live env's chrony a bounded chance (~30 s)
  to sync and then writes the RTC; with network the clock is right
  before anything is written to the target,
* `grub.d/01_puddle_fstab_clock` is installed into the target's
  `/etc/grub.d/`; it runs before `10_linux_zfs` on every `update-grub`,
  resets a future-dated fstab mtime and runs `daemon-reload` when
  systemd's view of fstab is stale. Silent otherwise; no network needed.
  For machines installed before this existed:
  `sudo install -m 0755 grub.d/01_puddle_fstab_clock /etc/grub.d/`.

Already stuck with an empty menu: boot via the GRUB command line, then
`sudo touch /etc/fstab && sudo systemctl daemon-reload && sudo update-grub`.

If a late-command fails, subiquity stops right there: everything after it
(cache copies, hostid, initramfs rebuild) never runs, and the pools are
never exported. Fixing up such a half-install by hand means doing all of
the remaining late-commands, not just the one that failed.

## Clevis / TPM auto-unlock

Out of scope for the installer: the LUKS keystore zvol
(`/dev/zvol/rpool/keystore`) is the binding point, and it exists
regardless. On the installed system (26.04 = dracut):

```sh
apt install clevis clevis-luks clevis-tpm2 clevis-dracut tpm2-tools
clevis luks bind -d /dev/zvol/rpool/keystore tpm2 '{"pcr_bank":"sha256","pcr_ids":"7"}'
dracut -f
```

The install-time passphrase stays as a fallback keyslot.

## Security notes

* The generated `user-data` contains the ZFS passphrase in clear text
  (in the early-command that writes the keyfile) and the salted password
  hash. The late-commands shred the in-installer keyfile and delete the
  installer's saved copy of the config, but **the seed USB/ISO itself
  still holds it — wipe or destroy the seed after installing**, and
  consider rotating the LUKS passphrase
  (`cryptsetup luksChangeKey /dev/zvol/rpool/keystore`) afterwards if
  the seed ever left your hands.
* bpool (and the ESP) are necessarily unencrypted; kernels and initrds
  are world-readable there, as in every stock Ubuntu ZFS install.

## Repo layout

| path | purpose |
|---|---|
| `generate.sh` | emits `out/user-data` + `out/meta-data` + `out/seed.iso` |
| `grub.d/01_puddle_fstab_clock` | GRUB drop-in embedded into every install (see "Clock skew and the empty GRUB menu") |
| `test/run-vm.sh` | 2-disk UEFI QEMU harness, interactive (GRUB edit, display window) |
| `test/vm.sh` | headless, scriptable version: direct-kernel boot with `autoinstall`, serial log, monitor socket for screenshots/typing |
| `test/mkseed.sh` | builds a *test-only* seed from generate.sh output that adds SSH access to the live installer and the target |

### Headless test loop (Linux + KVM)

```sh
./generate.sh --disk1 PDLTESTA0001 --disk2 PDLTESTB0002 \
    --user u --password test --zfs-passphrase test --out /tmp/pdl
test/mkseed.sh /tmp/pdl                       # -> /tmp/pdl/seed-test.iso
test/vm.sh install t ubuntu-26.04.1-live-server-amd64.iso /tmp/pdl/seed-test.iso
# qemu exits when the installer reboots; on failure it stays at
# "An error occurred" -- ssh -p 2222 pdldebug@127.0.0.1 (sudo, no password)
# VM_RTC=<utc timestamp> fakes a wrong BIOS clock, VM_NET_RESTRICT=1 goes offline
test/vm.sh boot t
test/vm.sh type t test                        # keystore passphrase
ssh -p 2222 u@127.0.0.1
```
