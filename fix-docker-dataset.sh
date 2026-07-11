#!/usr/bin/env bash
#
# puddle — de-scaffold the ZFS dataset hierarchy that Ubuntu's docker.io
# package grafts onto a flat ZFS-on-root layout.
#
# docker.io's postinst (debian/docker.io.postinst) runs its ZFS block on
# EVERY package configure — upgrades included, not just fresh installs.
# If zfs is present and / is a zfs dataset, it creates:
#     <pool>/var            canmount=off   (never mounted, scaffolding)
#     <pool>/var/lib        canmount=off   (never mounted, scaffolding)
#     <pool>/var/lib/docker                (mounted at /var/lib/docker)
# Its (re)creation guard is:
#     dockermnt="$(findmnt -n -o SOURCE /var/lib/docker || true)"
#     if echo "$dockermnt" | grep -qE '^$|/ROOT/'; then ... create ...
# i.e. it recreates whenever NOTHING is mounted exactly at
# /var/lib/docker (or a zsys-style <pool>/ROOT/... dataset is). A fully
# flat /var/lib/docker therefore gets re-polluted — and shadow-mounted
# over (overlay=on is the OpenZFS default) — on the next upgrade.
#
# So instead of flattening we rename the dataset to <pool>/docker with
# an explicit mountpoint=/var/lib/docker, and destroy the <pool>/var
# scaffolding. findmnt then reports <pool>/docker forever after, the
# guard never matches again, and no data is copied or moved — docker
# sees the identical filesystem before and after.
#
# Run as root on the installed system. Idempotent.
#
set -euo pipefail

err()  { echo "error: $*" >&2; exit 1; }
info() { echo "==> $*"; }

DOCKER_DIR=/var/lib/docker

[ "$(id -u)" = 0 ] || err "run as root"
command -v zfs >/dev/null 2>&1 || err "zfs not found"

# ------------------------------------------------------------- discovery ---
SRC=$(findmnt -n -o SOURCE "$DOCKER_DIR" || true)
[ -n "$SRC" ] || err "nothing is mounted at $DOCKER_DIR — either already flat
       (in which case the next docker.io upgrade will re-create the datasets;
       this script wants the dataset mounted so it can rename it) or the
       dataset is unmounted. Nothing done."
POOL=${SRC%%/*}
DST=$POOL/docker

case "$SRC" in
    "$DST")
        info "$DOCKER_DIR is already $DST; checking for leftover scaffolding"
        RENAME=0 ;;
    "$POOL/var/lib/docker")
        RENAME=1 ;;
    *)
        err "unexpected dataset at $DOCKER_DIR: $SRC (refusing to touch it)" ;;
esac

# live-restore would keep containers (and their mounts) alive across the
# daemon stop; the rename would then fail on the busy mountpoint
if command -v docker >/dev/null 2>&1 &&
   docker info --format '{{.LiveRestoreEnabled}}' 2>/dev/null | grep -qi true; then
    err "live-restore is enabled; stop all containers first or disable it"
fi

# ---------------------------------------------------------------- quiesce --
# docker.socket first: while it is active, any docker CLI/API touch would
# re-activate the daemon mid-surgery
info "stopping docker.socket, docker, containerd"
for u in docker.socket docker.service containerd.service; do
    systemctl stop "$u" 2>/dev/null || true
done

pgrep -x dockerd    >/dev/null && err "dockerd still running after stop"
pgrep -x containerd >/dev/null && err "containerd still running after stop"
pgrep -f containerd-shim >/dev/null && err "container shims still running"

# exactly one mount entry (the dataset itself) may remain under the dir;
# leftover overlay/shm/nsfs mounts mean a container is still holding on
NMOUNTS=$(findmnt -Rn -o TARGET "$DOCKER_DIR" | wc -l)
[ "$NMOUNTS" -le 1 ] || err "leftover mounts below $DOCKER_DIR:
$(findmnt -R "$DOCKER_DIR")"
if fuser -sm "$DOCKER_DIR" 2>/dev/null; then
    err "processes still using $DOCKER_DIR: $(fuser -vm "$DOCKER_DIR" 2>&1)"
fi

# ----------------------------------------------------------------- rename --
if [ "$RENAME" = 1 ]; then
    # pin the mountpoint locally BEFORE the rename: it currently reads
    # /var/lib/docker only via inheritance through the scaffolding, and a
    # bare rename to $DST would re-inherit as /docker. A local property
    # travels with the dataset. (Re-setting the same effective path does
    # not remount, and the dataset is idle anyway.)
    info "renaming $SRC -> $DST (mountpoint pinned to $DOCKER_DIR)"
    zfs set mountpoint="$DOCKER_DIR" "$SRC"
    zfs rename "$SRC" "$DST"
fi

NOW=$(findmnt -n -o SOURCE "$DOCKER_DIR" || true)
[ "$NOW" = "$DST" ] || err "$DOCKER_DIR is not mounted from $DST after rename (got: ${NOW:-nothing})"

# ---------------------------------------------------- destroy scaffolding --
if zfs list -H -o name "$POOL/var" >/dev/null 2>&1; then
    # refuse if anything but the two known scaffolding datasets lives there
    UNEXPECTED=$(zfs list -H -o name -r "$POOL/var" |
        grep -Ev "^$POOL/var(/lib)?\$" || true)
    [ -z "$UNEXPECTED" ] || err "unexpected datasets under $POOL/var — not destroying:
$UNEXPECTED"
    MOUNTED=$(zfs list -H -o name,mounted -r "$POOL/var" | awk '$2=="yes"{print $1}')
    [ -z "$MOUNTED" ] || err "scaffolding datasets are mounted — not destroying:
$MOUNTED"
    zfs list -H -t snapshot -o name -r "$POOL/var" 2>/dev/null |
        sed 's/^/    destroying snapshot: /'
    info "destroying $POOL/var scaffolding"
    zfs destroy -r "$POOL/var"
else
    info "no $POOL/var scaffolding present"
fi

# ---------------------------------------------------------------- restart --
info "starting containerd, docker"
systemctl start containerd.service
systemctl start docker.socket
systemctl start docker.service

docker info --format 'docker up: driver={{.Driver}} containers={{.Containers}} (running: {{.ContainersRunning}})' ||
    err "docker did not come back up — check: journalctl -u docker"

echo
info "done. current layout:"
zfs list -o name,used,mountpoint,canmount -r "$POOL"
echo
echo "docker.io's postinst guard (findmnt -n -o SOURCE $DOCKER_DIR) now sees"
echo "'$DST' on every future upgrade and will leave the layout alone."
