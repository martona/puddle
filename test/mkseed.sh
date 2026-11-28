#!/usr/bin/env bash
#
# Build a TEST seed from generate.sh output:  <dir>/seed-test.iso
#
#   mkseed.sh <generate.sh --out dir> [ssh public key file]
#
# Adds two things, both for VM debugging only:
#   * live-installer access: top-level cloud-config keys (outside
#     autoinstall:) add a 'pdldebug' user (bash, passwordless sudo, your
#     key) to the live environment, so a running or failed install can be
#     inspected over SSH (vm.sh forwards 127.0.0.1:$SSHPORT -> guest:22).
#     ('installer' also gets password 'test' + your key, but its login
#     shell is the subiquity client, not a shell.)
#   * autoinstall ssh: installs openssh-server in the target with your key
# Everything else in autoinstall: is passed through unchanged (it is
# re-serialized, so formatting/comments differ; the script checks the
# result is identical apart from the added ssh: key).
#
# NEVER use a test seed for a real install.
set -euo pipefail
d=${1:?usage: $0 <generate.sh output dir> [pubkey file]}
key_file=${2:-}
if [ -z "$key_file" ]; then
    for k in ~/.ssh/id_ed25519.pub ~/.ssh/id_rsa.pub ~/.ssh/*.pub; do
        [ -f "$k" ] && { key_file=$k; break; }
    done
fi
[ -f "$key_file" ] || { echo "no ssh public key found; pass one" >&2; exit 1; }

s=$d/.stage-test; rm -rf "$s"; mkdir -p "$s"
cp "$d/meta-data" "$s/meta-data"
KEY=$(cat "$key_file") python3 - "$d/user-data" "$s/user-data" <<'PY'
import copy, os, sys, yaml
src, dst = sys.argv[1:]
orig = yaml.safe_load(open(src))
d = copy.deepcopy(orig)
key = os.environ["KEY"]
d["autoinstall"]["ssh"] = {"install-server": True, "authorized-keys": [key],
                           "allow-pw": False}
d["ssh_pwauth"] = True
d["chpasswd"] = {"expire": False,
                 "users": [{"name": "installer", "password": "test", "type": "text"}]}
d["ssh_authorized_keys"] = [key]
# the server ISO's 'installer' user gets the subiquity client as its login
# shell, so add a plain root-capable debug user to the LIVE environment
d["users"] = ["default", {"name": "pdldebug", "shell": "/bin/bash",
                          "sudo": "ALL=(ALL) NOPASSWD:ALL",
                          "ssh_authorized_keys": [key]}]
with open(dst, "w") as f:
    f.write("#cloud-config\n")
    yaml.safe_dump(d, f, sort_keys=False, width=1000)
back = yaml.safe_load(open(dst))["autoinstall"]
back.pop("ssh")
assert back == orig["autoinstall"], "autoinstall changed beyond ssh:"
PY
cloud-localds "$d/seed-test.iso" "$s/user-data" "$s/meta-data" 2>/dev/null ||
    xorriso -as mkisofs -output "$d/seed-test.iso" -volid CIDATA -joliet -rock \
        "$s" >/dev/null 2>&1
rm -rf "$s"
echo "$d/seed-test.iso"
