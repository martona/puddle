#!/usr/bin/env bash
#
# puddle — generate an Ubuntu 26.04 autoinstall config that produces:
#   * bpool + rpool, mirrored across two disks if --disk2 is given,
#     single-vdev on one disk otherwise
#   * a minimal flat ZFS layout: exactly one dataset per pool
#     (rpool/root -> /, bpool/boot -> /boot); no ROOT/ubuntu_XXXX, no
#     USERDATA, no var/* (--flat drops even those two datasets; experimental)
#   * fully unattended install (identity + ZFS passphrase supplied here)
#   * rpool encrypted with the Ubuntu LUKS-keystore scheme (clevis-bindable
#     later, at your leisure — the keystore zvol is the binding point);
#     omit --zfs-passphrase for a plaintext rpool
#   * optionally (--docker-dataset) pre-creates rpool/docker mounted at
#     /var/lib/docker so docker.io's postinst won't graft its own
#     <pool>/var/lib/docker hierarchy onto the pool
#
# The installer itself is NOT modified; everything is driven through
# subiquity's autoinstall + curtin storage actions. The one thing curtin
# cannot do (create a mirror) is done in late-commands with `zpool attach`.
#
# Output: OUT_DIR/user-data, OUT_DIR/meta-data, and (if a mkisofs-alike is
# available) OUT_DIR/seed.iso — a cloud-init NoCloud seed labeled CIDATA.
#
# Usage example (mirrored + encrypted; drop --disk2/--zfs-passphrase for
# a single-disk and/or plaintext install):
#   ./generate.sh --disk1 /dev/vda --disk2 /dev/vdb \
#       --user marton --password changeme --zfs-passphrase hunter2 \
#       --hostname mybox
#
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# ---------------------------------------------------------------- defaults --
DISK1=/dev/vda
DISK2=
PDL_USER=ubuntu
PDL_PASSWORD=
PDL_PASSWORD_HASH=
PDL_REALNAME=
PDL_HOSTNAME=puddle
SEED_OUT=
ZFS_PASSPHRASE=
ENCRYPTION=1
FLAT=0
DOCKER_DATASET=0
ESP_SIZE=1G
BPOOL_SIZE=2G
RPOOL_SIZE=
LOCALE=en_US.UTF-8
KB_LAYOUT=us
TIMEZONE=geoip
OUT_DIR="$SCRIPT_DIR/out"

usage() {
    sed -n '2,28p' "$0" | sed 's/^# \{0,1\}//'
    cat <<'EOF'
Options:
  --disk1 SPEC          first disk (default /dev/vda)
  --disk2 SPEC          second disk; omit for a single-disk (non-mirrored)
                        install.
                        SPEC may be a kernel path (/dev/nvme0n1), a
                        /dev/disk/by-id/... name (model_serial style, NOT
                        wwn-/eui-), a /dev/disk/by-path/... name, or a raw
                        serial string. by-id/serial/by-path become subiquity
                        'match:' directives (kernel paths shift across boots;
                        subiquity never matches by-id symlinks via 'path:')
  --user NAME           admin username            (default ubuntu)
  --password PW         admin password (hashed at generation time)
  --password-hash H     pre-hashed password (crypt/$6$; overrides --password)
  --realname NAME       GECOS real name           (default: username)
  --hostname NAME       hostname                  (default puddle)
  --zfs-passphrase PW   keystore passphrase; omit for a plaintext rpool
  --no-encryption       plaintext rpool (implied when --zfs-passphrase
                        is omitted)
  --docker-dataset      pre-create rpool/docker mounted at /var/lib/docker.
                        Ubuntu's docker.io postinst detects ZFS-on-root and
                        creates <pool>/var/lib/docker plus canmount=off
                        scaffolding on EVERY package configure unless a
                        dataset is already mounted there; this satisfies
                        its guard from first boot
  --flat                EXPERIMENTAL: no datasets at all; the pool root
                        datasets are / and /boot. Failed update-grub
                        (10_linux_zfs) on first hardware contact — default
                        is now one dataset per pool (rpool/root, bpool/boot)
  --esp-size SIZE       EFI system partition size (default 1G)
  --bpool-size SIZE     boot pool partition size  (default 2G)
  --rpool-size SIZE     rpool partition size (default: rest of disk);
                        cap it to leave room for extra partitions after it
  --locale L            (default en_US.UTF-8)
  --keyboard L          keyboard layout           (default us)
  --timezone TZ         (default geoip)
  --out DIR             output directory          (default ./out)
  --iso PATH            seed ISO output path      (default <out>/seed.iso)
EOF
    exit "${1:-0}"
}

while [ $# -gt 0 ]; do
    case "$1" in
        --disk1)          DISK1=$2; shift 2 ;;
        --disk2)          DISK2=$2; shift 2 ;;
        --user)           PDL_USER=$2; shift 2 ;;
        --password)       PDL_PASSWORD=$2; shift 2 ;;
        --password-hash)  PDL_PASSWORD_HASH=$2; shift 2 ;;
        --realname)       PDL_REALNAME=$2; shift 2 ;;
        --hostname)       PDL_HOSTNAME=$2; shift 2 ;;
        --zfs-passphrase) ZFS_PASSPHRASE=$2; shift 2 ;;
        --no-encryption)  ENCRYPTION=0; shift ;;
        --docker-dataset) DOCKER_DATASET=1; shift ;;
        --flat)           FLAT=1; shift ;;
        --esp-size)       ESP_SIZE=$2; shift 2 ;;
        --bpool-size)     BPOOL_SIZE=$2; shift 2 ;;
        --rpool-size)     RPOOL_SIZE=$2; shift 2 ;;
        --locale)         LOCALE=$2; shift 2 ;;
        --keyboard)       KB_LAYOUT=$2; shift 2 ;;
        --timezone)       TIMEZONE=$2; shift 2 ;;
        --out)            OUT_DIR=$2; shift 2 ;;
        --iso)            SEED_OUT=$2; shift 2 ;;
        -h|--help)        usage 0 ;;
        *) echo "unknown option: $1" >&2; usage 1 ;;
    esac
done

[ -n "$PDL_REALNAME" ] || PDL_REALNAME=$PDL_USER

# ------------------------------------------------------------- validation --
err() { echo "error: $*" >&2; exit 1; }

MIRROR=0
if [ -n "$DISK2" ]; then
    MIRROR=1
    [ "$DISK1" != "$DISK2" ] || err "--disk1 and --disk2 must differ"
fi
# no passphrase -> plaintext rpool (same as --no-encryption)
[ -n "$ZFS_PASSPHRASE" ] || ENCRYPTION=0
if [ "$ENCRYPTION" = 0 ] && [ -n "$ZFS_PASSPHRASE" ]; then
    echo "warning: --zfs-passphrase ignored because of --no-encryption" >&2
fi
if [ -z "$PDL_PASSWORD_HASH" ] && [ -z "$PDL_PASSWORD" ]; then
    err "provide --password or --password-hash"
fi

# --------------------------------------------------------- password hash ---
if [ -z "$PDL_PASSWORD_HASH" ]; then
    if command -v openssl >/dev/null 2>&1; then
        PDL_PASSWORD_HASH=$(openssl passwd -6 "$PDL_PASSWORD")
    elif command -v python3 >/dev/null 2>&1 &&
         python3 -c 'import crypt' 2>/dev/null; then
        PDL_PASSWORD_HASH=$(python3 -c "import crypt,sys; print(crypt.crypt(sys.argv[1], crypt.mksalt(crypt.METHOD_SHA512)))" "$PDL_PASSWORD")
    elif mkpasswd -m sha-512 x 2>/dev/null | grep -q '^\$6\$'; then
        # the whois-package mkpasswd, not the expect one
        PDL_PASSWORD_HASH=$(mkpasswd -m sha-512 "$PDL_PASSWORD")
    else
        err "need openssl, python3(<3.13), or mkpasswd(whois) to hash the password; or pass --password-hash"
    fi
fi
case "$PDL_PASSWORD_HASH" in
    \$*) : ;;
    *) err "password hash does not look like a crypt hash: $PDL_PASSWORD_HASH" ;;
esac

# ----------------------------------------------------------- disk matching --
# Subiquity matches a disk action's 'path:' by EXACT equality against the
# probed kernel node (/dev/sda, /dev/nvme0n1 — see apply_autoinstall_config
# in subiquity/models/storage.py); /dev/disk/by-id/... symlinks never match.
# So: kernel paths pass through as path:, by-id names are converted to a
# match-by-ID_SERIAL glob, by-path names to a match-by-ID_PATH.
disk_selector() { # $1=user-supplied disk spec -> YAML selector fragment
    local spec=$1 base core
    case "$spec" in
        */by-id/wwn-*|*/by-id/nvme-eui.*)
            err "wwn-/eui- style by-id names carry no ID_SERIAL and subiquity
       has no wwn matcher. Use the model_serial form of the by-id link
       (e.g. nvme-Samsung_SSD_980_PRO_1TB_S5GXNX0T123456) or the kernel
       path (/dev/nvme0n1). List candidates with: ls -l /dev/disk/by-id/" ;;
        */by-id/*)
            base=${spec##*/}
            # strip the udev transport prefix to recover ID_SERIAL, then
            # match it as a glob for tolerance against prefix variations
            core=$(printf '%s' "$base" | sed -E 's/^(ata|nvme|scsi|sas|usb|mmc|virtio)-//')
            echo "match: {serial: '*$core*'}" ;;
        */by-path/*)
            echo "match: {id_path: '${spec##*/}'}" ;;
        /dev/*)
            echo "path: $spec" ;;
        *)
            # not a path at all: treat as a raw serial (glob-matched)
            echo "match: {serial: '*$spec*'}" ;;
    esac
}
SEL1=$(disk_selector "$DISK1")
SEL2=
[ "$MIRROR" = 1 ] && SEL2=$(disk_selector "$DISK2")

# ------------------------------------------------------------ size parsing --
# Sizes are emitted as exact byte integers: human-suffix strings pass through
# several parsers (subiquity dehumanize, curtin human2bytes) whose semantics
# we'd rather not depend on.
to_bytes() { # 2G / 512M / 1073741824 -> bytes
    local v=$1
    if [[ $v =~ ^([0-9]+)([KkMmGgTt])?$ ]]; then
        local n=${BASH_REMATCH[1]} u=${BASH_REMATCH[2]}
        case "${u^^}" in
            K) echo $((n << 10)) ;;
            M) echo $((n << 20)) ;;
            G) echo $((n << 30)) ;;
            T) echo $((n << 40)) ;;
            *) echo "$n" ;;
        esac
    else
        err "cannot parse size: $v (use e.g. 2G, 512M, or bytes)"
    fi
}
ESP_SIZE_IN=$ESP_SIZE
BPOOL_SIZE_IN=$BPOOL_SIZE
ESP_SIZE=$(to_bytes "$ESP_SIZE")
BPOOL_SIZE=$(to_bytes "$BPOOL_SIZE")

# a partition smaller than one 4Kn sector rounds to 0 sectors and sfdisk
# dies with 'Failed to add partition: Invalid argument' — catch absurd
# values here instead
if [ "$ESP_SIZE" -lt $((100 << 20)) ]; then
    err "--esp-size $ESP_SIZE_IN parses to $ESP_SIZE bytes — implausibly small.
       Bare numbers are bytes; did you mean ${ESP_SIZE_IN}G?"
fi
if [ "$BPOOL_SIZE" -lt $((512 << 20)) ]; then
    err "--bpool-size $BPOOL_SIZE_IN parses to $BPOOL_SIZE bytes — implausibly small.
       Bare numbers are bytes; did you mean ${BPOOL_SIZE_IN}G?"
fi

# rpool: -1 (curtin: rest of disk) unless capped with --rpool-size
if [ -n "$RPOOL_SIZE" ]; then
    RPOOL_SIZE_IN=$RPOOL_SIZE
    RPOOL_SIZE=$(to_bytes "$RPOOL_SIZE")
    if [ "$RPOOL_SIZE" -lt $((1 << 30)) ]; then
        err "--rpool-size $RPOOL_SIZE_IN parses to $RPOOL_SIZE bytes — implausibly small.
       Bare numbers are bytes; did you mean ${RPOOL_SIZE_IN}G?"
    fi
else
    RPOOL_SIZE=-1
fi

mkdir -p "$OUT_DIR"

# ------------------------------------------------------------- user-data ---
UD="$OUT_DIR/user-data"

# --- header, identity, basics
cat > "$UD" <<EOF
#cloud-config
autoinstall:
  version: 1

  locale: $LOCALE
  keyboard:
    layout: $KB_LAYOUT
  timezone: $TIMEZONE

  identity:
    realname: '$PDL_REALNAME'
    hostname: $PDL_HOSTNAME
    username: $PDL_USER
    password: '$PDL_PASSWORD_HASH'

  refresh-installer:
    update: false

  shutdown: reboot
EOF

# No zfsutils early-command is needed on the server ISO: curtin installs
# zfsutils-linux into the live environment itself when the storage config
# has zpool/zfs actions (curtin/block/deps.py).
cat >> "$UD" <<'EOF'

  early-commands:
    # ---- clock. Everything the installer writes carries the live env's
    # idea of "now"; a BIOS clock that's ahead (e.g. set to a UTC+8 local
    # time at the factory) leaves the target full of future-dated files,
    # which later breaks update-grub (see 01_puddle_fstab_clock below).
    # The live env's chrony normally steps the clock within seconds of
    # boot when NTP is reachable; give it a bounded chance if it hasn't
    # yet, then persist the result to the RTC. Offline: continue as is.
    - |
      synced() { [ "$(timedatectl show -p NTPSynchronized --value 2>/dev/null)" = yes ]; }
      if ! synced; then
        if command -v chronyc >/dev/null 2>&1; then
          chronyc waitsync 6 1 0 5 >/dev/null 2>&1 && chronyc makestep >/dev/null 2>&1
        else
          i=0; while [ $i -lt 30 ] && ! synced; do i=$((i+1)); sleep 1; done
        fi
      fi
      if synced; then
        hwclock --systohc --utc 2>/dev/null || true
        echo "puddle: clock synced, RTC updated: $(date -u)"
      else
        echo "puddle: clock NOT synced (no NTP?), continuing: $(date -u)" >&2
      fi
      true
EOF

if [ "$ENCRYPTION" = 1 ]; then
    B64_PASS=$(printf '%s' "$ZFS_PASSPHRASE" | base64 -w0)
    cat >> "$UD" <<EOF
    # keystore passphrase for curtin (storage config references this path);
    # base64 sidesteps shell quoting; no trailing newline in the decoded
    # bytes, so the keyfile matches what you type at the boot prompt
    - echo $B64_PASS | base64 -d > /run/zfs.key && chmod 0600 /run/zfs.key
EOF
fi

# --- storage
# In the default layout the pool roots hold the mountpoint (inherited) but
# canmount=off; one child dataset per pool is the actual filesystem —
# the shape Ubuntu's 10_linux_zfs GRUB generator is tested against.
# With --flat the pool roots ARE the filesystems (canmount=on, no datasets).
if [ "$FLAT" = 1 ]; then
    POOL_CANMOUNT="'on'"
    ROOT_DATASET=rpool
else
    POOL_CANMOUNT="'off'"
    ROOT_DATASET=rpool/root
fi

cat >> "$UD" <<EOF

  storage:
    version: 2
    swap:
      size: 0
    config:
      - {type: disk, id: disk1, $SEL1, ptable: gpt,
         wipe: superblock-recursive, preserve: false}
EOF

if [ "$MIRROR" = 1 ]; then
    cat >> "$UD" <<EOF
      - {type: disk, id: disk2, $SEL2, ptable: gpt,
         wipe: superblock-recursive, preserve: false}

      # ESPs on both disks; both marked grub_device so grub-multi-install
      # keeps them in sync on grub package updates. Only the first is in
      # fstab at /boot/efi. GPT partition names are cosmetic: only the
      # desktop installer (curtin v2 partitioning) writes them; the server
      # installer's v1 partitioner ignores partition_name.
      - {type: partition, id: esp1, device: disk1, number: 1, size: $ESP_SIZE,
         flag: boot, wipe: superblock, grub_device: true,
         partition_name: PDL-ESP-A}
      - {type: partition, id: esp2, device: disk2, number: 1, size: $ESP_SIZE,
         flag: boot, wipe: superblock, grub_device: true,
         partition_name: PDL-ESP-B}
      - {type: format, id: esp1-fs, volume: esp1, fstype: fat32, label: EFI1}
      - {type: format, id: esp2-fs, volume: esp2, fstype: fat32, label: EFI2}
      - {type: mount, id: esp1-mount, device: esp1-fs, path: /boot/efi}

      # pool partitions on both disks; the pools are created on disk1 only
      # (curtin has no mirror support) and mirrored via 'zpool attach' in
      # late-commands.
      - {type: partition, id: bpart1, device: disk1, number: 2,
         size: $BPOOL_SIZE, wipe: superblock, partition_name: PDL-BPOOL-A}
      - {type: partition, id: bpart2, device: disk2, number: 2,
         size: $BPOOL_SIZE, wipe: superblock, partition_name: PDL-BPOOL-B}
      - {type: partition, id: rpart1, device: disk1, number: 3, size: $RPOOL_SIZE,
         wipe: superblock, partition_name: PDL-RPOOL-A}
      - {type: partition, id: rpart2, device: disk2, number: 3, size: $RPOOL_SIZE,
         wipe: superblock, partition_name: PDL-RPOOL-B}
EOF
else
    cat >> "$UD" <<EOF

      # single-disk layout. GPT partition names are cosmetic (written by
      # the desktop installer only; see the mirrored layout's note).
      - {type: partition, id: esp1, device: disk1, number: 1, size: $ESP_SIZE,
         flag: boot, wipe: superblock, grub_device: true,
         partition_name: PDL-ESP-A}
      - {type: format, id: esp1-fs, volume: esp1, fstype: fat32, label: EFI1}
      - {type: mount, id: esp1-mount, device: esp1-fs, path: /boot/efi}

      # pool partitions; single-vdev pools, no mirroring
      - {type: partition, id: bpart1, device: disk1, number: 2,
         size: $BPOOL_SIZE, wipe: superblock, partition_name: PDL-BPOOL-A}
      - {type: partition, id: rpart1, device: disk1, number: 3, size: $RPOOL_SIZE,
         wipe: superblock, partition_name: PDL-RPOOL-A}
EOF
fi

cat >> "$UD" <<EOF

      # bpool: the pool root dataset IS /boot. GRUB-readable feature set
      # copied verbatim from subiquity's guided-zfs code
      # (subiquity/common/storage/manipulator.py: zfs_boot_features).
      # version: null cancels curtin's insane version=28 default.
      - type: zpool
        id: bpool
        pool: bpool
        vdevs: [bpart1]
        mountpoint: /boot
        default_features: false
        pool_properties:
          ashift: 12
          autotrim: 'on'
          version: null
          feature@async_destroy: enabled
          feature@bookmarks: enabled
          feature@embedded_data: enabled
          feature@empty_bpobj: enabled
          feature@enabled_txg: enabled
          feature@extensible_dataset: enabled
          feature@filesystem_limits: enabled
          feature@hole_birth: enabled
          feature@large_blocks: enabled
          feature@lz4_compress: enabled
          feature@spacemap_histogram: enabled
        fs_properties:
          canmount: $POOL_CANMOUNT
          acltype: posixacl
          atime: null
          compression: lz4
          devices: 'off'
          normalization: formD
          relatime: 'on'
          sync: standard
          xattr: sa
EOF

if [ "$FLAT" = 0 ]; then
    cat >> "$UD" <<EOF
      - {type: zfs, id: bpool-boot, pool: bpool, volume: /boot,
         properties: {canmount: 'on', mountpoint: /boot}}
EOF
fi

cat >> "$UD" <<EOF

      # rpool: mountpoint / inherited from the pool root; the actual rootfs
      # is rpool/root (or the pool root itself with --flat).
      - type: zpool
        id: rpool
        pool: rpool
        vdevs: [rpart1]
        mountpoint: /
EOF

if [ "$ENCRYPTION" = 1 ]; then
    cat >> "$UD" <<EOF
        encryption_style: luks_keystore
        keyfile: /run/zfs.key
EOF
fi

cat >> "$UD" <<EOF
        pool_properties:
          ashift: 12
          autotrim: 'on'
          version: null
        fs_properties:
          canmount: $POOL_CANMOUNT
          acltype: posixacl
          atime: null
          compression: lz4
          devices: 'off'
          dnodesize: auto
          normalization: formD
          relatime: 'on'
          sync: standard
          xattr: sa
EOF

if [ "$FLAT" = 0 ]; then
    cat >> "$UD" <<EOF
      - {type: zfs, id: rpool-root, pool: rpool, volume: /root,
         properties: {canmount: 'on', mountpoint: /}}
EOF
fi

if [ "$DOCKER_DATASET" = 1 ]; then
    cat >> "$UD" <<EOF

      # docker.io's postinst creates <pool>/var/lib/docker (plus
      # canmount=off /var and /var/lib scaffolding) on EVERY package
      # configure whenever nothing is mounted at /var/lib/docker
      # (findmnt guard in debian/docker.io.postinst). Pre-creating the
      # dataset with an explicit mountpoint satisfies that guard from
      # first boot, so the pool never grows the scaffolding hierarchy.
      - {type: zfs, id: rpool-docker, pool: rpool, volume: /docker,
         properties: {canmount: 'on', mountpoint: /var/lib/docker}}
EOF
fi

# --- late-commands
cat >> "$UD" <<EOF

  late-commands:
    - udevadm settle
EOF

if [ "$MIRROR" = 1 ]; then
    # quoted heredoc: the script is emitted verbatim (no \$ escaping)
    cat >> "$UD" <<'EOF'

    # ---- turn both pools into mirrors using disk2's partitions.
    # The new partition is found via curtin's device map (storage action
    # id -> kernel node, /var/log/installer/device-map.json, written by
    # both installers). NOT via /dev/disk/by-partlabel: the server
    # installer runs curtin's v1 partitioner (subiquity's storage version
    # comes from the kernel cmdline, subiquity-storage-version=, default 1;
    # 'storage: version: 2' in autoinstall does not change it) and v1
    # silently ignores partition_name, so by-partlabel doesn't exist there.
    # A by-id link to the same node is preferred so the pool records a
    # persistent name. The existing vdev is read from zpool status because
    # curtin picks its own alias for it.
    - |
      set -eu
      map=/var/log/installer/device-map.json
      attach() { # pool, device-map action id, partlabel fallback
        dev=$(sed -n "s/.*\"$2\": *\"\([^\"]*\)\".*/\1/p" "$map" 2>/dev/null || true)
        [ -n "$dev" ] || dev=/dev/disk/by-partlabel/$3
        if [ ! -b "$dev" ]; then
          echo "puddle: no block device for $2 (tried '$dev')" >&2; exit 1
        fi
        real=$(readlink -f "$dev")
        for l in /dev/disk/by-id/*; do
          if [ "$(readlink -f "$l")" = "$real" ]; then dev=$l; break; fi
        done
        old=$(zpool status -P "$1" | awk '$1 ~ /^\// {print $1; exit}')
        echo "puddle: zpool attach -w $1 $old $dev"
        zpool attach -w "$1" "$old" "$dev"
      }
      attach bpool bpart2 PDL-BPOOL-B
      attach rpool rpart2 PDL-RPOOL-B
EOF
fi

cat >> "$UD" <<EOF

    # ---- pool cachefile + zfs-list.cache into the target, post-attach so
    # they describe the final pool shape (avoids LP: #1993318; same dance as
    # subiquity's own examples/ai-zfs-efi-simple.yaml).
    - zpool set cachefile= bpool
    - zpool set cachefile= rpool
    - cp /etc/zfs/zpool.cache /target/etc/zfs/
    - mkdir -p /etc/zfs/zfs-list.cache /target/etc/zfs/zfs-list.cache
    - truncate -s 0 /etc/zfs/zfs-list.cache/bpool
    - truncate -s 0 /etc/zfs/zfs-list.cache/rpool
    - >-
      env -i ZEVENT_POOL=bpool ZED_ZEDLET_DIR=/etc/zfs/zed.d
      ZEVENT_SUBCLASS=history_event ZFS=zfs
      ZEVENT_HISTORY_INTERNAL_NAME=create
      /etc/zfs/zed.d/history_event-zfs-list-cacher.sh
    - >-
      env -i ZEVENT_POOL=rpool ZED_ZEDLET_DIR=/etc/zfs/zed.d
      ZEVENT_SUBCLASS=history_event ZFS=zfs
      ZEVENT_HISTORY_INTERNAL_NAME=create
      /etc/zfs/zed.d/history_event-zfs-list-cacher.sh
    - >-
      sh -c 'sed -E "s|\\t/target/?|\\t/|g" /etc/zfs/zfs-list.cache/bpool
      > /target/etc/zfs/zfs-list.cache/bpool'
    - >-
      sh -c 'sed -E "s|\\t/target/?|\\t/|g" /etc/zfs/zfs-list.cache/rpool
      > /target/etc/zfs/zfs-list.cache/rpool'
    - rm -f /etc/zfs/zfs-list.cache/bpool /etc/zfs/zfs-list.cache/rpool

    # ---- verify the target can boot from zfs (verification ONLY — no apt:
    # the install may be offline, and curtin curthooks already installs
    # zfs-initramfs or zfs-dracut to match the target's initrd system,
    # raising if it can't). 26.04 is dracut-based.
    - >-
      curtin in-target --target=/target -- sh -c
      'dpkg -s zfs-initramfs >/dev/null 2>&1 ||
      dpkg -s zfs-dracut >/dev/null 2>&1'

    # ---- bootfs, so root=zfs:AUTO (manual/recovery boots) finds the root;
    # GRUB's generated entries name the dataset explicitly either way
    - zpool set bootfs=$ROOT_DATASET rpool

    # ---- hostid + initramfs. The pools were created under the LIVE
    # environment's hostid, which the target doesn't share on the server
    # ISO (there zfsutils is installed into live env and target
    # separately, each generating its own /etc/hostid); a pool stamped
    # with a foreign hostid won't auto-import in the initramfs if it was
    # ever left unexported. And curthooks built the initramfs BEFORE the
    # zpool attach + cachefile copy above, so it carries the
    # single-vdev zpool.cache. Sync the hostid, then rebuild.
    - sh -c '[ ! -s /etc/hostid ] || cp -f /etc/hostid /target/etc/hostid'
    - >-
      curtin in-target --target=/target -- sh -c
      'if command -v dracut >/dev/null 2>&1; then dracut -f --regenerate-all;
      else update-initramfs -u -k all; fi'
EOF

# GRUB drop-in, embedded from grub.d/ (single source of truth; the same
# file can be installed by hand on existing systems). CRs are stripped in
# case of a CRLF checkout; indented into the YAML literal block.
DROPIN="$SCRIPT_DIR/grub.d/01_puddle_fstab_clock"
[ -f "$DROPIN" ] || err "missing $DROPIN"
grep -q '^PDL$' "$DROPIN" && err "$DROPIN must not contain a line 'PDL'"
{
    cat <<'EOF'

    # ---- GRUB drop-in guarding 10_linux_zfs against mount(8)'s stale-
    # fstab hint (an empty boot menu otherwise; details in the script,
    # grub.d/01_puddle_fstab_clock in the puddle repo)
    - |
      cat > /target/etc/grub.d/01_puddle_fstab_clock <<'PDL'
EOF
    tr -d '\r' < "$DROPIN" | sed 's/^/      /'
    cat <<'EOF'
      PDL
      chmod 0755 /target/etc/grub.d/01_puddle_fstab_clock
EOF
} >> "$UD"

cat >> "$UD" <<EOF

    # ---- GRUB sanity check, verification ONLY. 10_linux_zfs writes
    # entries as root=ZFS="rpool/root" (quoted!), so match just the key.
    # NO fallback to 10_linux: Ubuntu patches it to skip zfs entirely, so
    # disabling 10_linux_zfs would leave grub.cfg with no kernel entries.
    - >-
      curtin in-target --target=/target -- sh -c
      'grep -q "root=ZFS=" /boot/grub/grub.cfg'

    # ---- zram swap (nothing swap-shaped on the pools)
    - >-
      sh -c 'printf "[zram0]\\nzram-size = min(ram / 2, 4096)\\n"
      > /target/etc/systemd/zram-generator.conf'
    - >-
      curtin in-target --target=/target -- sh -c
      'apt-get install -y systemd-zram-generator ||
      echo "WARNING: zram generator not installed (no network?)"'
EOF

if [ "$ENCRYPTION" = 1 ]; then
    cat >> "$UD" <<EOF

    # ---- scrub secrets from the installer environment (best effort; the
    # seed media itself still holds this file — wipe it after installing)
    - sh -c 'shred -u /run/zfs.key 2>/dev/null || rm -f /run/zfs.key'
EOF
fi

cat >> "$UD" <<EOF
    - >-
      sh -c 'rm -f /target/var/log/installer/autoinstall-user-data
      /target/autoinstall.yaml 2>/dev/null; true'
EOF

# ------------------------------------------------------------- meta-data ---
cat > "$OUT_DIR/meta-data" <<EOF
instance-id: puddle-$(date +%s)
local-hostname: $PDL_HOSTNAME
EOF

# ------------------------------------------------------- optional checks ---
if command -v python3 >/dev/null 2>&1; then
    if python3 - "$UD" <<'PYEOF'
import sys
try:
    import yaml
except ImportError:
    sys.exit(2)
with open(sys.argv[1]) as f:
    data = yaml.safe_load(f)
ai = data["autoinstall"]
assert ai["version"] == 1
cfg = ai["storage"]["config"]
types = [a["type"] for a in cfg]
assert types.count("zpool") == 2, types
print("YAML OK: %d storage actions, %d late-commands"
      % (len(cfg), len(ai["late-commands"])))
PYEOF
    then :
    elif [ $? = 2 ]; then
        echo "note: pyyaml not available, skipping YAML validation"
    else
        err "generated YAML failed validation — this is a bug in generate.sh"
    fi
fi

# ------------------------------------------------------------- seed image --
# Exactly user-data + meta-data are staged into a clean directory first, so
# no stray files (like a previous seed.iso) end up inside the image.
SEED=${SEED_OUT:-"$OUT_DIR/seed.iso"}
STAGE="$OUT_DIR/.seed-stage"
rm -rf "$STAGE" "$SEED"
mkdir -p "$STAGE"
cp "$UD" "$STAGE/user-data"
cp "$OUT_DIR/meta-data" "$STAGE/meta-data"

build_seed_windows() { # native fallback via IMAPI2 COM (no extra tools)
    local ps
    ps=$(command -v powershell.exe || command -v pwsh.exe) || return 1
    command -v cygpath >/dev/null 2>&1 || return 1
    local ps1="$OUT_DIR/.make-iso.ps1"
    cat > "$ps1" <<'PSEOF'
param([string]$SeedDir, [string]$OutFile, [string]$VolId = 'CIDATA')
$ErrorActionPreference = 'Stop'
$fsi = New-Object -ComObject IMAPI2FS.MsftFileSystemImage
$fsi.FileSystemsToCreate = 3   # ISO9660 + Joliet
$fsi.VolumeName = $VolId
$fsi.Root.AddTree($SeedDir, $false)
$img = $fsi.CreateResultImage()
Add-Type -TypeDefinition @"
using System;
using System.IO;
using System.Runtime.InteropServices;
using System.Runtime.InteropServices.ComTypes;
public static class IsoWriter {
    public static void Write(string path, object stream, int blockSize, int totalBlocks) {
        IStream i = (IStream)stream;
        using (FileStream o = File.Create(path)) {
            byte[] buf = new byte[blockSize];
            IntPtr pcb = Marshal.AllocHGlobal(4);
            try {
                for (int b = 0; b < totalBlocks; b++) {
                    i.Read(buf, blockSize, pcb);
                    o.Write(buf, 0, Marshal.ReadInt32(pcb));
                }
            } finally { Marshal.FreeHGlobal(pcb); }
        }
    }
}
"@
[IsoWriter]::Write($OutFile, $img.ImageStream, $img.BlockSize, $img.TotalBlocks)
PSEOF
    "$ps" -NoProfile -NonInteractive -ExecutionPolicy Bypass \
        -File "$(cygpath -w "$ps1")" \
        -SeedDir "$(cygpath -w "$STAGE")" \
        -OutFile "$(cygpath -w "$SEED")" >/dev/null
    local rc=$?
    rm -f "$ps1"
    [ $rc -eq 0 ] && [ -s "$SEED" ]
}

SEED_TOOL=
if command -v cloud-localds >/dev/null 2>&1; then
    cloud-localds "$SEED" "$STAGE/user-data" "$STAGE/meta-data" && SEED_TOOL=cloud-localds
elif command -v xorriso >/dev/null 2>&1; then
    xorriso -as mkisofs -output "$SEED" -volid CIDATA -joliet -rock \
        "$STAGE" >/dev/null 2>&1 && SEED_TOOL=xorriso
elif command -v genisoimage >/dev/null 2>&1; then
    genisoimage -output "$SEED" -volid CIDATA -joliet -rock \
        "$STAGE" >/dev/null 2>&1 && SEED_TOOL=genisoimage
elif command -v mkisofs >/dev/null 2>&1; then
    mkisofs -output "$SEED" -volid CIDATA -joliet -rock \
        "$STAGE" >/dev/null 2>&1 && SEED_TOOL=mkisofs
elif build_seed_windows; then
    SEED_TOOL="PowerShell/IMAPI2"
fi
rm -rf "$STAGE"

if [ -n "$SEED_TOOL" ]; then
    if [ "$ENCRYPTION" = 1 ]; then
        echo "wrote $SEED ($SEED_TOOL) — contains the ZFS passphrase; guard it"
    else
        echo "wrote $SEED ($SEED_TOOL)"
    fi
else
    echo "note: seed ISO not built (no cloud-localds/xorriso/genisoimage/mkisofs/powershell)."
    echo "      On any Linux box:"
    echo "      genisoimage -output seed.iso -volid CIDATA -joliet -rock user-data meta-data"
fi

echo
echo "generated: $UD"
if [ "$RPOOL_SIZE" = -1 ]; then
    RPOOL_DESC=rest-of-disk
else
    RPOOL_DESC="$((RPOOL_SIZE >> 20)) MiB (capped; space after it stays free)"
fi
echo "layout per disk: ESP $((ESP_SIZE >> 20)) MiB | bpool $((BPOOL_SIZE >> 20)) MiB | rpool $RPOOL_DESC"
echo
echo "To install: boot the Ubuntu 26.04 desktop or live-server ISO with the"
echo "seed attached (second CD/USB labeled CIDATA), edit the GRUB entry ('e')"
echo "and append the word:  autoinstall   to the linux line, then boot"
echo "(F10/Ctrl-X)."
echo
if [ "$MIRROR" = 1 ]; then
    echo "WARNING: this will unconditionally wipe $DISK1 and $DISK2."
else
    echo "WARNING: this will unconditionally wipe $DISK1."
fi
