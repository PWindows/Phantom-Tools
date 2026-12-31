#!/usr/bin/env bash
# Invoked by the installer over pinned SSH after cloud-init has finished.
set -euo pipefail
umask 077
[[ $EUID == 0 && ( $# == 6 || $# == 7 ) ]] || {
    echo "Use as root: activate.sh gateway guest hyperv-scsi0-lun1 version gameMiB wingsSha256 [existingVolumeUuid]" >&2
    exit 1
}
exec 9>/run/lock/phantom-bootstrap.lock
flock -n 9 || { echo "Another installer is running" >&2; exit 1; }
exec /usr/bin/python3 -IB /usr/local/lib/phantom-tools/guest/membrane.py activate "$@"
