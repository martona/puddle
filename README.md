# debiquity

Unattended Ubuntu 26.04 ZFS-on-root install with **mirrored pools** and a
**perfectly flat dataset layout** — without modifying the installer.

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

There is also `--flat` (the pool root datasets ARE the filesystems, zero
child datasets): the ZFS side of it works — pools were created, encrypted
and populated on real hardware — but `update-grub` (Ubuntu's
`/etc/grub.d/10_linux_zfs` generator, ~1000 lines of `set -e` shell
that's only CI-tested against the nested layout) failed during curthooks
on first contact, which aborts the install before late-commands can
patch around it. Treat `--flat` as experimental until that's root-caused.

## How it works

No installer patching. Everything is driven through subiquity's
**autoinstall** with an explicit curtin `storage.config` — the same
mechanism the GUI uses internally, minus the GUI's opinions:

1. Both disks get identical GPT: ESP (1G) + bpool partition (2G) + rpool
   partition (rest).
2. `zpool` storage actions build **flat** bpool/rpool on **disk 1 only**
   (curtin's `zpool create` cannot express a mirror — a multi-vdev list
   silently makes a *stripe*; verified in `curtin/block/zfs.py`).
3. `late-commands` run `zpool attach -w` for each pool onto disk 2's
   partitions. An attached vdev becomes a first-class `mirror-0` —
   indistinguishable from a create-time mirror. Resilvering a fresh
   install takes seconds to minutes.
4. Both ESPs are marked `grub_device: true` so Ubuntu's grub-multi-install
   maintains both on package updates; only the first is fstab-mounted at
   `/boot/efi`.
5. Identity (user/password hash) and the ZFS keystore passphrase are
   supplied in the config; zero prompts.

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

## Usage

```sh
./generate.sh \
    --disk1 /dev/disk/by-id/nvme-FOO --disk2 /dev/disk/by-id/nvme-BAR \
    --user marton --password '...' --zfs-passphrase '...' \
    --hostname mybox --clevis
```

Produces `out/user-data`, `out/meta-data`, and a NoCloud CIDATA seed ISO
(`out/seed.iso`, or wherever `--iso PATH` points). The ISO is built with
the first available of `cloud-localds`, `xorriso`, `genisoimage`,
`mkisofs` — or, on Windows (Git Bash), natively via PowerShell's IMAPI2
COM API, so no extra tooling is needed anywhere. Only `user-data` and
`meta-data` are staged into the image, never stray files from `out/`.
A FAT32 USB stick labeled `CIDATA` containing the two files works
instead of the seed ISO. Either way the seed **contains the ZFS
passphrase** — wipe it after installing.

### Disk selection — read this before pointing at real hardware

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

The `zpool attach` late-commands don't depend on disk paths at all: all
six partitions carry GPT partition names (`DQ-ESP-A` … `DQ-RPOOL-B`) and
the mirrors are attached via `/dev/disk/by-partlabel/`.

Then boot the **Ubuntu 26.04 Desktop ISO** with the seed attached as a
second CD/USB, press `e` at GRUB, append the word `autoinstall` to the
`linux` line, and boot. It wipes both disks and runs to completion with
no interaction, ending in a reboot.

Defaults are VM-friendly (`/dev/vda`, `/dev/vdb`) so the bare command
with just credentials works for the test loop below.

## Clevis / TPM auto-unlock — later, not here

Out of scope for the installer: the LUKS keystore zvol
(`/dev/zvol/rpool/keystore`) is the binding point, and it exists
regardless. On the installed system (26.04 = dracut):

```sh
apt install clevis clevis-luks clevis-tpm2 clevis-dracut tpm2-tools
clevis luks bind -d /dev/zvol/rpool/keystore tpm2 '{"pcr_bank":"sha256","pcr_ids":"7"}'
dracut -f
```

The install-time passphrase stays valid as a fallback keyslot. Whether
clevis-dracut unlocks a non-crypttab LUKS zvol early enough in boot is a
thing to test then — not an installer concern.

## Test loop (do this before real hardware)

This was built *blind* — the design is verified against installer source,
but only a VM run proves it. Iterate:

```sh
./generate.sh --user test --password test --zfs-passphrase test
test/run-vm.sh ~/isos/ubuntu-26.04-desktop-amd64.iso --fresh
# after install+reboot:
test/run-vm.sh --boot-installed
```

Checklist for a successful run:

- [ ] installer runs to completion with zero dialogs
- [ ] first boot reaches the keystore passphrase prompt, then the desktop
- [ ] `zpool status` shows `mirror-0` in both pools, no resilver pending
- [ ] `zfs list` shows exactly: `bpool`, `rpool`, `rpool/keystore` — nothing else
- [ ] `zpool get compatibility,version bpool` sane; `zfs get encryption rpool` = aes-256-gcm
- [ ] `findmnt /boot /boot/efi` correct; second ESP populated
      (`efibootmgr -v` shows entries for both disks)
- [ ] survives `zpool offline rpool <disk1-part>` + reboot from disk 2
      (detach/reattach to restore)
- [ ] kernel update (`apt install --reinstall linux-image-generic`) →
      `update-grub` still emits `root=ZFS=rpool` entries

Known things the VM loop may surface, with planned fixes already in place:

* **GRUB menu generation**: Ubuntu's `/etc/grub.d/10_linux_zfs` was
  written for the nested layout. A late-command checks `grub.cfg` for
  `root=ZFS=rpool` and, if missing, disables `10_linux_zfs` so upstream
  `10_linux` (which handles pool-root fine: `LINUX_ROOT_DEVICE=ZFS=rpool`)
  takes over — and fails the install loudly if even that didn't work.
* **Subiquity validator quirks** on a zpool with zero `zfs` children:
  believed fine per `ai-zfs-efi-simple.yaml`; if 26.04 regressed this,
  fallback is one dataset per pool (`bpool/boot`, `rpool/root`) — still
  flat, just not pool-root-flat.
* **grub-multi-install** behavior with two ESPs marked `grub_device`:
  if it only writes the first ESP, add a manual clone + `efibootmgr -c`
  late-command.

## Caveats you accepted by going flat

* **No boot environments, ever.** Pool root datasets can't be renamed,
  destroyed, or clone-swapped. Snapshots + rollback still work.
* Rescue systems must import with `zpool import -R /mnt rpool` or the
  pool will try to mount over the rescue root.
* UEFI only. (BIOS + mirrored ZFS boot is a different, worse adventure.)

## Security notes

* The generated `user-data` contains the ZFS passphrase in clear text
  (in the early-command that writes the keyfile) and the salted password
  hash. The late-commands shred the in-installer keyfile and delete the
  installer's saved copy of the config, but **the seed USB/ISO itself
  still holds it — wipe or destroy the seed after installing**, and
  consider `zfs change-key rpool` / rotating the LUKS passphrase
  (`cryptsetup luksChangeKey /dev/zvol/rpool/keystore`) afterwards if
  the seed ever left your hands.
* bpool (and the ESP) are necessarily unencrypted; kernels and initrds
  are world-readable there, as in every stock Ubuntu ZFS install.

## Repo layout

| path | purpose |
|---|---|
| `generate.sh` | emits `out/user-data` + `out/meta-data` + `out/seed.iso` |
| `test/run-vm.sh` | 2-disk UEFI QEMU harness for the iterate-until-green loop |
