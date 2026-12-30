#!/usr/bin/env bash
# Called only after the host validates ownership of System.vhdx and Servers.vhdx.
set -euo pipefail
die() { echo "$*" >&2; exit 1; }
[[ $1 == hyperv-scsi0-lun1 ]] || die "Unexpected disk identifier"
root=$(findmnt -nro SOURCE /)
rootdisk=$(lsblk -ndo PKNAME "$root")
[[ -n $rootdisk ]] || die "Cannot resolve partition containing /"
shopt -s nullglob
address=$(lsblk -dnro HCTL "/dev/$rootdisk")
[[ $address =~ ^[0-9]+:[0-9]+:[0-9]+:0$ ]] || die "System VHDX must be on LUN 0"
paths=(/sys/class/scsi_device/"${address%:0}:1"/device/block/*)
[[ ${#paths[@]} == 1 ]] || die "Expected one disk at LUN 1 on the system disk controller"
disk=/dev/${paths[0]##*/}
[[ -b $disk && $disk != "/dev/$rootdisk" && $(lsblk -dnro TYPE "$disk") == disk ]] || die "Unexpected data disk"
[[ $(blockdev --getsize64 "$disk") == 137438953472 ]] || die "Unexpected capacity"
[[ $(lsblk -nrpo NAME "$disk") == "$disk" ]] || die "Data disk has partitions or dependents"
target=/var/lib/pelican/volumes
record=/etc/phantom-tools/volume-uuid
if [[ ! -e $record ]]; then
    [[ ! -e /etc/phantom-tools/bootstrap-complete ]] || die "Missing data disk ownership record"
    [[ -z $(wipefs -n --noheadings -o TYPE "$disk") && -z $(lsblk -nro MOUNTPOINTS "$disk") ]] || die "Refusing existing storage"
    uuidgen --random > "$record.new"
    mv "$record.new" "$record"
fi
uuid=$(<"$record")
[[ $uuid =~ ^[a-f0-9-]{36}$ ]] || die "Invalid recorded UUID"
if [[ -z $(wipefs -n --noheadings -o TYPE "$disk") ]]; then
    [[ ! -e /etc/phantom-tools/bootstrap-complete && -z $(lsblk -nro MOUNTPOINTS "$disk") ]] || die "Unexpected blank data volume"
    mkfs.ext4 -U "$uuid" -L phantom-games "$disk"
fi
[[ $(blkid -s UUID -o value "$disk") == "$uuid" && $(blkid -s TYPE -o value "$disk") == ext4 ]] || die "Data volume identity mismatch"
install -d "$target"
if ! mountpoint -q "$target"; then
    [[ -z $(ls -A "$target") && -z $(lsblk -nro MOUNTPOINTS "$disk") ]] || die "Mount would shadow existing data"
fi
entry="UUID=$uuid $target ext4 defaults,nodev,nosuid 0 2"
if ! grep -Fxq "$entry" /etc/fstab; then
    if awk -v p="$target" '$2==p {found=1} END{exit !found}' /etc/fstab; then die "Mount already configured"; fi
    printf '%s\n' "$entry" >> /etc/fstab
fi
systemctl daemon-reload
mountpoint -q "$target" || mount "$target"
[[ $(findmnt -nro UUID --mountpoint "$target") == "$uuid" ]] || die "Wrong mounted filesystem"
