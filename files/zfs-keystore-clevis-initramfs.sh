#!/bin/sh
#
# initramfs-tools init-premount script: unlock the ZFS LUKS keystore via
# clevis (e.g. TPM2) before the zfs mountroot script would prompt for it.
#
# EXPERIMENTAL. Strategy: import rpool without mounting (-N) so the
# keystore zvol appears, clevis-unlock it, load the pool key from
# system.key, then tidy up. If anything fails we exit cleanly and the
# stock zfs initramfs flow falls back to its interactive prompt.
#
PREREQ=""
prereqs() { echo "$PREREQ"; }
case "$1" in
    prereqs) prereqs; exit 0 ;;
esac

. /scripts/functions

POOL=rpool
ZVOL=/dev/zvol/$POOL/keystore
DM=keystore-$POOL

command -v clevis >/dev/null 2>&1 || exit 0
command -v zpool  >/dev/null 2>&1 || exit 0

modprobe zfs 2>/dev/null || true

# make the keystore zvol appear; harmless if the zfs script re-imports later
if ! zpool list "$POOL" >/dev/null 2>&1; then
    zpool import -N "$POOL" 2>/dev/null || exit 0
fi
udevadm settle 2>/dev/null || true

[ -e "$ZVOL" ] || exit 0
[ -e /dev/mapper/$DM ] && exit 0

# no TPM / no binding / PCR mismatch -> silent fallback to the prompt
clevis luks unlock -d "$ZVOL" -n "$DM" 2>/dev/null || exit 0

if [ -e /dev/mapper/$DM ]; then
    mkdir -p /run/keystore/$POOL
    if mount -o ro /dev/mapper/$DM /run/keystore/$POOL 2>/dev/null; then
        zfs load-key -L "file:///run/keystore/$POOL/system.key" "$POOL" \
            2>/dev/null || true
        umount /run/keystore/$POOL 2>/dev/null || true
    fi
    cryptsetup close "$DM" 2>/dev/null || true
fi

exit 0
