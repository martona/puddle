#!/usr/bin/env bash
#
# Iterate on the autoinstall config in a 2-disk UEFI QEMU VM.
# Run on Linux or WSL2 (WSLg gives you the display window).
#
# usage: ./run-vm.sh /path/to/ubuntu-26.04-{desktop,live-server}-amd64.iso [--fresh]
#        ./run-vm.sh --boot-installed        # boot the result, no ISO
#
# First boot: at the GRUB menu press 'e', append " autoinstall" to the
# linux line, press F10. The install must then run to completion with
# zero interaction — any dialog that appears is a bug to fix.
#
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
WORK="$SCRIPT_DIR/vm"
SEED="$SCRIPT_DIR/../out/seed.iso"
DISK_SZ=25G
MEM=4096

ISO=
FRESH=0
BOOT_INSTALLED=0
for arg in "$@"; do
    case "$arg" in
        --fresh)          FRESH=1 ;;
        --boot-installed) BOOT_INSTALLED=1 ;;
        *)                ISO=$arg ;;
    esac
done

mkdir -p "$WORK"

# OVMF firmware (package: ovmf)
OVMF_CODE=
for c in /usr/share/OVMF/OVMF_CODE_4M.fd /usr/share/OVMF/OVMF_CODE.fd; do
    [ -f "$c" ] && OVMF_CODE=$c && break
done
[ -n "$OVMF_CODE" ] || { echo "install the 'ovmf' package" >&2; exit 1; }
OVMF_VARS_SRC=${OVMF_CODE/CODE/VARS}
[ -f "$WORK/vars.fd" ] || cp "$OVMF_VARS_SRC" "$WORK/vars.fd"

if [ "$FRESH" = 1 ]; then
    rm -f "$WORK/a.qcow2" "$WORK/b.qcow2"
    cp "$OVMF_VARS_SRC" "$WORK/vars.fd"
fi
[ -f "$WORK/a.qcow2" ] || qemu-img create -f qcow2 "$WORK/a.qcow2" "$DISK_SZ"
[ -f "$WORK/b.qcow2" ] || qemu-img create -f qcow2 "$WORK/b.qcow2" "$DISK_SZ"

ARGS=(
    -machine q35,accel=kvm -cpu host -m "$MEM" -smp 2
    -drive "if=pflash,format=raw,readonly=on,file=$OVMF_CODE"
    -drive "if=pflash,format=raw,file=$WORK/vars.fd"
    -drive "file=$WORK/a.qcow2,if=virtio,format=qcow2"
    -drive "file=$WORK/b.qcow2,if=virtio,format=qcow2"
    -device virtio-net,netdev=n0 -netdev user,id=n0
)

if [ "$BOOT_INSTALLED" = 0 ]; then
    [ -n "$ISO" ] || { echo "usage: $0 <desktop-or-server-iso> [--fresh]" >&2; exit 1; }
    [ -f "$SEED" ] || { echo "run ../generate.sh first (seed.iso missing)" >&2; exit 1; }
    ARGS+=(
        -drive "file=$ISO,media=cdrom,readonly=on"
        -drive "file=$SEED,media=cdrom,readonly=on"
        -boot d
    )
    echo ">>> at GRUB: press 'e', append ' autoinstall' to the linux line, F10"
fi

# to test TPM-dependent things in the VM, install swtpm and uncomment:
# mkdir -p "$WORK/tpm"
# swtpm socket --tpmstate dir="$WORK/tpm" --ctrl type=unixio,path="$WORK/tpm/sock" --tpm2 &
# ARGS+=(-chardev "socket,id=chrtpm,path=$WORK/tpm/sock"
#        -tpmdev emulator,id=tpm0,chardev=chrtpm -device tpm-tis,tpmdev=tpm0)

exec qemu-system-x86_64 "${ARGS[@]}"
