#!/usr/bin/env bash
#
# debiquity — generate an Ubuntu 26.04 autoinstall config that produces:
#   * mirrored bpool + rpool across two disks
#   * a perfectly flat ZFS layout: the pool root datasets ARE the filesystems
#     (rpool -> /, bpool -> /boot); no ROOT/ubuntu_XXXX, no USERDATA, no var/*
#   * fully unattended install (identity + ZFS passphrase supplied here)
#   * rpool encrypted with the Ubuntu LUKS-keystore scheme (clevis-bindable)
#
# The installer itself is NOT modified; everything is driven through
# subiquity's autoinstall + curtin storage actions. The one thing curtin
# cannot do (create a mirror) is done in late-commands with `zpool attach`.
#
# Output: OUT_DIR/user-data, OUT_DIR/meta-data, and (if a mkisofs-alike is
# available) OUT_DIR/seed.iso — a cloud-init NoCloud seed labeled CIDATA.
#
# Usage example (defaults target a 2-disk QEMU VM):
#   ./generate.sh --disk1 /dev/vda --disk2 /dev/vdb \
#       --user marton --password changeme --zfs-passphrase hunter2 \
#       --hostname mybox --clevis
#
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# ---------------------------------------------------------------- defaults --
DISK1=/dev/vda
DISK2=/dev/vdb
DQ_USER=ubuntu
DQ_PASSWORD=
DQ_PASSWORD_HASH=
DQ_REALNAME=
DQ_HOSTNAME=debiquity
ZFS_PASSPHRASE=
ENCRYPTION=1
CLEVIS=0
ESP_SIZE=1G
BPOOL_SIZE=2G
LOCALE=en_US.UTF-8
KB_LAYOUT=us
TIMEZONE=geoip
OUT_DIR="$SCRIPT_DIR/out"

usage() {
    sed -n '2,20p' "$0" | sed 's/^# \{0,1\}//'
    cat <<'EOF'
Options:
  --disk1 SPEC          first disk (default /dev/vda)
  --disk2 SPEC          second disk (default /dev/vdb)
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
  --hostname NAME       hostname                  (default debiquity)
  --zfs-passphrase PW   keystore passphrase; required unless --no-encryption
  --no-encryption       plaintext rpool
  --clevis              install clevis in target + TPM2 keystore unlock glue
  --esp-size SIZE       EFI system partition size (default 1G)
  --bpool-size SIZE     boot pool partition size  (default 2G)
  --locale L            (default en_US.UTF-8)
  --keyboard L          keyboard layout           (default us)
  --timezone TZ         (default geoip)
  --out DIR             output directory          (default ./out)
EOF
    exit "${1:-0}"
}

while [ $# -gt 0 ]; do
    case "$1" in
        --disk1)          DISK1=$2; shift 2 ;;
        --disk2)          DISK2=$2; shift 2 ;;
        --user)           DQ_USER=$2; shift 2 ;;
        --password)       DQ_PASSWORD=$2; shift 2 ;;
        --password-hash)  DQ_PASSWORD_HASH=$2; shift 2 ;;
        --realname)       DQ_REALNAME=$2; shift 2 ;;
        --hostname)       DQ_HOSTNAME=$2; shift 2 ;;
        --zfs-passphrase) ZFS_PASSPHRASE=$2; shift 2 ;;
        --no-encryption)  ENCRYPTION=0; shift ;;
        --clevis)         CLEVIS=1; shift ;;
        --esp-size)       ESP_SIZE=$2; shift 2 ;;
        --bpool-size)     BPOOL_SIZE=$2; shift 2 ;;
        --locale)         LOCALE=$2; shift 2 ;;
        --keyboard)       KB_LAYOUT=$2; shift 2 ;;
        --timezone)       TIMEZONE=$2; shift 2 ;;
        --out)            OUT_DIR=$2; shift 2 ;;
        -h|--help)        usage 0 ;;
        *) echo "unknown option: $1" >&2; usage 1 ;;
    esac
done

[ -n "$DQ_REALNAME" ] || DQ_REALNAME=$DQ_USER

# ------------------------------------------------------------- validation --
err() { echo "error: $*" >&2; exit 1; }

[ "$DISK1" != "$DISK2" ] || err "--disk1 and --disk2 must differ"
if [ "$ENCRYPTION" = 1 ] && [ -z "$ZFS_PASSPHRASE" ]; then
    err "--zfs-passphrase is required (or pass --no-encryption)"
fi
if [ "$CLEVIS" = 1 ] && [ "$ENCRYPTION" = 0 ]; then
    err "--clevis makes no sense with --no-encryption"
fi
if [ -z "$DQ_PASSWORD_HASH" ] && [ -z "$DQ_PASSWORD" ]; then
    err "provide --password or --password-hash"
fi

# --------------------------------------------------------- password hash ---
if [ -z "$DQ_PASSWORD_HASH" ]; then
    if command -v openssl >/dev/null 2>&1; then
        DQ_PASSWORD_HASH=$(openssl passwd -6 "$DQ_PASSWORD")
    elif command -v python3 >/dev/null 2>&1 &&
         python3 -c 'import crypt' 2>/dev/null; then
        DQ_PASSWORD_HASH=$(python3 -c "import crypt,sys; print(crypt.crypt(sys.argv[1], crypt.mksalt(crypt.METHOD_SHA512)))" "$DQ_PASSWORD")
    elif mkpasswd -m sha-512 x 2>/dev/null | grep -q '^\$6\$'; then
        # the whois-package mkpasswd, not the expect one
        DQ_PASSWORD_HASH=$(mkpasswd -m sha-512 "$DQ_PASSWORD")
    else
        err "need openssl, python3(<3.13), or mkpasswd(whois) to hash the password; or pass --password-hash"
    fi
fi
case "$DQ_PASSWORD_HASH" in
    \$*) : ;;
    *) err "password hash does not look like a crypt hash: $DQ_PASSWORD_HASH" ;;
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
SEL2=$(disk_selector "$DISK2")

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
    realname: '$DQ_REALNAME'
    hostname: $DQ_HOSTNAME
    username: $DQ_USER
    password: '$DQ_PASSWORD_HASH'

  refresh-installer:
    update: false

  shutdown: reboot

  early-commands:
    # server live env lacks zfs userspace; no-op on the desktop ISO
    - command -v zpool >/dev/null 2>&1 || apt-get install -y zfsutils-linux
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
cat >> "$UD" <<EOF

  storage:
    version: 2
    swap:
      size: 0
    config:
      - {type: disk, id: disk1, $SEL1, ptable: gpt,
         wipe: superblock-recursive, preserve: false}
      - {type: disk, id: disk2, $SEL2, ptable: gpt,
         wipe: superblock-recursive, preserve: false}

      # ESPs on both disks; both marked grub_device so grub-multi-install
      # keeps them in sync on grub package updates. Only the first is in
      # fstab at /boot/efi. GPT partition names give late-commands stable
      # /dev/disk/by-partlabel/ handles regardless of device naming.
      - {type: partition, id: esp1, device: disk1, number: 1, size: $ESP_SIZE,
         flag: boot, wipe: superblock, grub_device: true,
         partition_name: DQ-ESP-A}
      - {type: partition, id: esp2, device: disk2, number: 1, size: $ESP_SIZE,
         flag: boot, wipe: superblock, grub_device: true,
         partition_name: DQ-ESP-B}
      - {type: format, id: esp1-fs, volume: esp1, fstype: fat32, label: EFI1}
      - {type: format, id: esp2-fs, volume: esp2, fstype: fat32, label: EFI2}
      - {type: mount, id: esp1-mount, device: esp1-fs, path: /boot/efi}

      # pool partitions on both disks; the pools are created on disk1 only
      # (curtin has no mirror support) and mirrored via 'zpool attach' in
      # late-commands.
      - {type: partition, id: bpart1, device: disk1, number: 2,
         size: $BPOOL_SIZE, wipe: superblock, partition_name: DQ-BPOOL-A}
      - {type: partition, id: bpart2, device: disk2, number: 2,
         size: $BPOOL_SIZE, wipe: superblock, partition_name: DQ-BPOOL-B}
      - {type: partition, id: rpart1, device: disk1, number: 3, size: -1,
         wipe: superblock, partition_name: DQ-RPOOL-A}
      - {type: partition, id: rpart2, device: disk2, number: 3, size: -1,
         wipe: superblock, partition_name: DQ-RPOOL-B}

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
          canmount: 'on'
          acltype: posixacl
          atime: null
          compression: lz4
          devices: 'off'
          normalization: formD
          relatime: 'on'
          sync: standard
          xattr: sa

      # rpool: the pool root dataset IS /. canmount:'on' overrides curtin's
      # canmount=off default and makes subiquity treat the zpool itself as
      # the rootfs mount (MountlikeNames includes "zpool").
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
          canmount: 'on'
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

# --- late-commands
cat >> "$UD" <<EOF

  late-commands:
    # ---- turn both pools into mirrors using disk2's partitions, addressed
    # by the GPT partition names set above. The existing vdev path is read
    # from zpool status because curtin picks its own alias for the device.
    - udevadm settle
    - >-
      sh -c 'set -e;
      old=\$(zpool status -P bpool | awk '\''\$1 ~ /^\\// {print \$1; exit}'\'');
      zpool attach -w bpool "\$old" /dev/disk/by-partlabel/DQ-BPOOL-B'
    - >-
      sh -c 'set -e;
      old=\$(zpool status -P rpool | awk '\''\$1 ~ /^\\// {print \$1; exit}'\'');
      zpool attach -w rpool "\$old" /dev/disk/by-partlabel/DQ-RPOOL-B'

    # ---- pool cachefile + zfs-list.cache into the target, post-attach so
    # they describe the mirrored pools (avoids LP: #1993318; same dance as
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

    # ---- make sure the target can actually boot from zfs
    - >-
      curtin in-target --target=/target -- sh -c
      'dpkg -s zfs-initramfs >/dev/null 2>&1 ||
      apt-get install -y zfsutils-linux zfs-initramfs'

    # ---- flat-layout GRUB guard: Ubuntu's 10_linux_zfs expects the nested
    # BOOT/ROOT dataset scheme; if grub.cfg came out without a zfs root,
    # fall back to upstream 10_linux (which handles pool-root fine) and
    # fail loudly if that still didn't work.
    - >-
      curtin in-target --target=/target -- sh -c
      'grep -q "root=ZFS=rpool" /boot/grub/grub.cfg ||
      { [ -e /etc/grub.d/10_linux_zfs ] && chmod -x /etc/grub.d/10_linux_zfs;
      update-grub && grep -q "root=ZFS=rpool" /boot/grub/grub.cfg; }'

    # ---- zram swap (nothing swap-shaped on the pools)
    - >-
      sh -c 'printf "[zram0]\\nzram-size = min(ram / 2, 4096)\\n"
      > /target/etc/systemd/zram-generator.conf'
    - >-
      curtin in-target --target=/target -- sh -c
      'apt-get install -y systemd-zram-generator ||
      echo "WARNING: zram generator not installed (no network?)"'
EOF

if [ "$CLEVIS" = 1 ]; then
    B64_BIND=$(base64 -w0 < "$SCRIPT_DIR/files/clevis-keystore-bind.sh")
    B64_HOOK=$(base64 -w0 < "$SCRIPT_DIR/files/zfs-keystore-clevis-initramfs.sh")
    cat >> "$UD" <<EOF

    # ---- clevis: packages + TPM2 keystore-unlock glue (EXPERIMENTAL).
    # Binding happens post-first-boot on the real machine:
    #   sudo clevis-keystore-bind
    - >-
      curtin in-target --target=/target -- apt-get install -y
      clevis clevis-luks clevis-tpm2 clevis-initramfs tpm2-tools
    - >-
      sh -c 'echo $B64_BIND | base64 -d
      > /target/usr/local/sbin/clevis-keystore-bind &&
      chmod 0755 /target/usr/local/sbin/clevis-keystore-bind'
    - mkdir -p /target/etc/initramfs-tools/scripts/init-premount
    - >-
      sh -c 'echo $B64_HOOK | base64 -d
      > /target/etc/initramfs-tools/scripts/init-premount/zfs-keystore-clevis &&
      chmod 0755 /target/etc/initramfs-tools/scripts/init-premount/zfs-keystore-clevis'
    - curtin in-target --target=/target -- update-initramfs -u
EOF
fi

cat >> "$UD" <<EOF

    # ---- scrub secrets from the installer environment (best effort; the
    # seed media itself still holds this file — wipe it after installing)
    - sh -c 'shred -u /run/zfs.key 2>/dev/null || rm -f /run/zfs.key'
    - >-
      sh -c 'rm -f /target/var/log/installer/autoinstall-user-data
      /target/autoinstall.yaml 2>/dev/null; true'
EOF

# ------------------------------------------------------------- meta-data ---
cat > "$OUT_DIR/meta-data" <<EOF
instance-id: debiquity-$(date +%s)
local-hostname: $DQ_HOSTNAME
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
SEED="$OUT_DIR/seed.iso"
if command -v cloud-localds >/dev/null 2>&1; then
    cloud-localds "$SEED" "$UD" "$OUT_DIR/meta-data"
    echo "wrote $SEED (cloud-localds)"
elif command -v xorriso >/dev/null 2>&1; then
    xorriso -as mkisofs -output "$SEED" -volid CIDATA -joliet -rock \
        "$UD" "$OUT_DIR/meta-data" >/dev/null 2>&1
    echo "wrote $SEED (xorriso)"
elif command -v genisoimage >/dev/null 2>&1; then
    genisoimage -output "$SEED" -volid CIDATA -joliet -rock \
        "$UD" "$OUT_DIR/meta-data" >/dev/null 2>&1
    echo "wrote $SEED (genisoimage)"
else
    echo "note: no cloud-localds/xorriso/genisoimage found — seed.iso not built."
    echo "      Build it on any Linux box with:"
    echo "      genisoimage -output seed.iso -volid CIDATA -joliet -rock user-data meta-data"
fi

echo
echo "generated: $UD"
echo "layout per disk: ESP $((ESP_SIZE >> 20)) MiB | bpool $((BPOOL_SIZE >> 20)) MiB | rpool rest-of-disk"
echo
echo "To install: boot the Ubuntu 26.04 DESKTOP ISO with the seed attached"
echo "(second CD/USB labeled CIDATA), edit the GRUB entry ('e') and append"
echo "the word:  autoinstall   to the linux line, then boot (F10/Ctrl-X)."
echo
echo "WARNING: this will unconditionally wipe $DISK1 and $DISK2."
