#!/usr/bin/env bash
#
# Headless, scriptable 2-disk UEFI test VM for puddle (Linux + KVM host).
# Unlike run-vm.sh this needs no GRUB editing and no display: the ISO's
# kernel is booted directly with "autoinstall console=ttyS0", the serial
# console is logged to a file, and the QEMU monitor socket is used for
# screenshots and for typing (e.g. the keystore passphrase at first boot).
#
#   vm.sh install <name> <iso> <seed.iso>   fresh disks + NVRAM, autoinstall
#   vm.sh boot <name>                       boot the installed disks
#   vm.sh mon <name> <monitor command...>   send an HMP command
#   vm.sh shot <name> [file.png]            screendump of the VGA console
#   vm.sh type <name> <text>                type text + Enter on the console
#   vm.sh stop <name>
#
# State lives in $PUDDLE_VM_DIR/vm-<name> (default ~/puddle-test).
# SSHPORT (default 2222) is forwarded from 127.0.0.1 to the guest's :22.
#
# VM_RTC sets the guest RTC (qemu -rtc base=...), e.g. a UTC timestamp
# 8 hours ahead to simulate a mis-set BIOS clock.
# VM_NET_RESTRICT=1 cuts the guest off from the network (port forward
# to :22 still works) to simulate an offline install.
#
# Disks are emulated NVMe with serials PDLTESTA0001 / PDLTESTB0002, so
# generate with:  --disk1 PDLTESTA0001 --disk2 PDLTESTB0002
#
# The install VM exits instead of rebooting (-no-reboot): "qemu exited"
# means the installer finished; an error leaves it running at
# "An error occurred. Press enter to start a shell" (check the serial log).
# Useful in that shell: <cmd> >/dev/ttyS0 2>&1  sends output to the log.
#
# Needs: qemu-system-x86_64, qemu-img, OVMF (ovmf package), socat, 7z.
# If /dev/kvm isn't accessible to you, QEMU is run via sudo.
set -euo pipefail
T=${PUDDLE_VM_DIR:-$HOME/puddle-test}
[ $# -ge 2 ] || { sed -n '2,27p' "$0" | sed 's/^# \{0,1\}//'; exit 1; }
cmd=$1; name=$2; shift 2
W=$T/vm-$name
MON=$W/mon.sock
SSHPORT=${SSHPORT:-2222}
SUDO=
[ -r /dev/kvm ] && [ -w /dev/kvm ] || SUDO=sudo

OVMF_CODE= OVMF_VARS=
for c in /usr/share/OVMF/OVMF_CODE_4M.fd /usr/share/OVMF/OVMF_CODE.fd; do
    [ -f "$c" ] && { OVMF_CODE=$c; OVMF_VARS=${c/CODE/VARS}; break; }
done

mon() { printf '%s\n' "$*" | socat - "UNIX-CONNECT:$MON" | tr -d '\r' | grep -v '^(qemu)' || true; }

start() { # extra qemu args...
    [ -n "$OVMF_CODE" ] || { echo "install the 'ovmf' package" >&2; exit 1; }
    rm -f "$MON"
    local rtc=() restrict=
    [ -z "${VM_RTC:-}" ] || rtc=(-rtc "base=$VM_RTC")
    [ "${VM_NET_RESTRICT:-0}" != 1 ] || restrict=",restrict=on"
    $SUDO qemu-system-x86_64 -name "puddle-$name" \
        -machine q35,accel=kvm -cpu host -m 6144 -smp 4 \
        -drive "if=pflash,format=raw,readonly=on,file=$OVMF_CODE" \
        -drive "if=pflash,format=raw,file=$W/vars.fd" \
        -drive "file=$W/a.qcow2,if=none,id=da,format=qcow2" \
        -device "nvme,drive=da,serial=PDLTESTA0001" \
        -drive "file=$W/b.qcow2,if=none,id=db,format=qcow2" \
        -device "nvme,drive=db,serial=PDLTESTB0002" \
        -device virtio-net,netdev=n0 \
        -netdev "user,id=n0,hostfwd=tcp:127.0.0.1:$SSHPORT-:22$restrict" \
        "${rtc[@]}" \
        -display none -vga std \
        -serial "file:$W/serial-$(date +%H%M%S).log" \
        -monitor "unix:$MON,server,nowait" \
        -pidfile "$W/qemu.pid" -daemonize "$@"
    [ -z "$SUDO" ] || sudo chown "$(id -u):$(id -g)" \
        "$W"/qemu.pid "$W"/serial-*.log "$MON" "$W"/vars.fd
}

stopvm() {
    if [ -f "$W/qemu.pid" ]; then
        $SUDO kill "$(cat "$W/qemu.pid")" 2>/dev/null || true
        sleep 1
    fi
}

key_for() { # one char -> qemu sendkey name
    local c=$1
    case "$c" in
        [a-z0-9]) echo "$c" ;;
        [A-Z])    echo "shift-${c,,}" ;;
        ' ') echo spc ;;          '-') echo minus ;;        '.') echo dot ;;
        '/') echo slash ;;        '_') echo shift-minus ;;  '>') echo shift-dot ;;
        '<') echo shift-comma ;;  '|') echo shift-backslash ;;
        '=') echo equal ;;        ',') echo comma ;;        ';') echo semicolon ;;
        ':') echo shift-semicolon ;; '*') echo shift-8 ;;   '&') echo shift-7 ;;
        '$') echo shift-4 ;;      '"') echo shift-apostrophe ;;
        "'") echo apostrophe ;;   '(') echo shift-9 ;;      ')') echo shift-0 ;;
        '+') echo shift-equal ;;  '@') echo shift-2 ;;      '#') echo shift-3 ;;
        '~') echo shift-grave_accent ;; '!') echo shift-1 ;;
        '[') echo bracket_left ;; ']') echo bracket_right ;;
        '{') echo shift-bracket_left ;; '}') echo shift-bracket_right ;;
        '\') echo backslash ;;
        *) echo "unsupported char: $c" >&2; return 1 ;;
    esac
}

case "$cmd" in
install)
    [ $# -eq 2 ] || { echo "usage: $0 install <name> <iso> <seed.iso>" >&2; exit 1; }
    iso=$(readlink -f "$1") seed=$2
    stopvm
    $SUDO rm -rf "$W"; mkdir -p "$W/k"
    cp "$OVMF_VARS" "$W/vars.fd"
    qemu-img create -q -f qcow2 "$W/a.qcow2" 20G
    qemu-img create -q -f qcow2 "$W/b.qcow2" 20G
    7z e -y -o"$W/k" "$iso" casper/vmlinuz casper/initrd >/dev/null
    cp "$seed" "$W/seed.iso"
    start -drive "file=$iso,media=cdrom,readonly=on" \
          -drive "file=$W/seed.iso,media=cdrom,readonly=on" \
          -kernel "$W/k/vmlinuz" -initrd "$W/k/initrd" \
          -append "autoinstall console=tty0 console=ttyS0,115200 ---" \
          -no-reboot
    echo "started install: $W (serial log: $(ls -t "$W"/serial-*.log | head -1))" ;;
boot)
    stopvm
    start
    echo "booted: $W" ;;
mon)  mon "$@" ;;
shot)
    f=${1:-$W/shot.png}; rm -f "$f"
    mon "screendump $f -f png" >/dev/null; sleep 0.5
    [ -z "$SUDO" ] || sudo chown "$(id -u):$(id -g)" "$f"
    echo "$f" ;;
type)
    # keys sent too fast get dropped/garbled by the guest; 40ms is reliable
    s=$1
    for ((i=0; i<${#s}; i++)); do
        mon "sendkey $(key_for "${s:i:1}")" >/dev/null; sleep 0.04
    done
    mon "sendkey ret" >/dev/null ;;
stop) stopvm ;;
*) echo "unknown command: $cmd" >&2; exit 1 ;;
esac
