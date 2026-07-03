#!/bin/bash
#
# clevis-keystore-bind — bind the ZFS keystore (LUKS zvol) to the local TPM2
# so the system can boot without a passphrase. Run once, as root, on the
# installed machine (needs the real TPM — do not run in a throwaway VM
# unless it has an emulated TPM you intend to keep).
#
# The passphrase you gave at install time remains valid as a fallback
# LUKS keyslot; clevis adds its own slot.
#
set -euo pipefail

KEYSTORE=/dev/zvol/rpool/keystore
PIN=${1:-tpm2}
CFG=${2:-'{"pcr_bank":"sha256","pcr_ids":"7"}'}

[ "$(id -u)" = 0 ] || { echo "run as root" >&2; exit 1; }
[ -e "$KEYSTORE" ] || { echo "$KEYSTORE not found — is rpool imported?" >&2; exit 1; }

for cmd in clevis cryptsetup; do
    command -v "$cmd" >/dev/null || { echo "$cmd not installed" >&2; exit 1; }
done

echo "Binding $KEYSTORE with pin '$PIN' config '$CFG'"
echo "(you will be prompted for the existing keystore passphrase)"
clevis luks bind -d "$KEYSTORE" "$PIN" "$CFG"

echo "Regenerating initramfs so the unlock hook can use the new binding..."
update-initramfs -u

# best-effort: remove any leftover installer copy of the autoinstall config
# (it contains the keystore passphrase in an early-command)
rm -f /var/log/installer/autoinstall-user-data 2>/dev/null || true

echo "Done. Reboot to test; the passphrase prompt remains as fallback."
