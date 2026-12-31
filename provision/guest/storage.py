"""Membrane storage. Tools has already checked both VHDX identifiers on the host."""
import os
from pathlib import Path
import re
import subprocess
import tempfile


STATE = Path("/etc/phantom-tools")
TARGET = Path("/var/lib/pelican/volumes")
FSTAB = Path("/etc/fstab")
SIZE = 128 * 1024**3


def require(condition, message):
    if not condition:
        raise RuntimeError(message)


def run(*args):
    return subprocess.check_output(args, text=True, stdin=subprocess.DEVNULL).strip()


def write(path, text, mode=0o600):
    """Persist a checkpoint before any operation it authorizes."""
    with tempfile.NamedTemporaryFile(dir=path.parent, mode="w", delete=False) as out:
        out.write(text)
        os.fchmod(out.fileno(), mode)
        out.flush()
        os.fsync(out.fileno())
    os.replace(out.name, path)
    directory = os.open(path.parent, os.O_DIRECTORY)
    try:
        os.fsync(directory)
    finally:
        os.close(directory)


def data_disk():
    root = run("findmnt", "-nro", "SOURCE", "/")
    parent = run("lsblk", "-ndo", "PKNAME", root)
    require(re.fullmatch(r"sd[a-z]+", parent), "Cannot identify system disk")
    address = run("lsblk", "-dnro", "HCTL", "/dev/" + parent)
    require(re.fullmatch(r"\d+:\d+:\d+:0", address), "Expected system disk on LUN 0")
    sibling = address[:-1] + "1"
    paths = list(Path("/sys/class/scsi_device", sibling, "device/block").glob("*"))
    require(len(paths) == 1 and paths[0].name != parent, "Expected one separate disk on LUN 1")
    disk = "/dev/" + paths[0].name
    require(Path(disk).is_block_device() and run("lsblk", "-dnro", "TYPE", disk) == "disk"
            and run("lsblk", "-dnro", "HCTL", disk) == sibling, "Unexpected game device")
    require(run("blockdev", "--getsize64", disk) == str(SIZE), "Expected 128 GiB game disk")
    require(run("lsblk", "-nrpo", "NAME", disk) == disk, "Partitions or dependents on game disk")
    return disk


def signatures(disk):
    return run("wipefs", "--no-act", "--noheadings", "--output", "TYPE", disk)


def verify_filesystem(disk, uuid):
    # Low-level probe bypasses stale libblkid cache and rejects ambiguous signatures.
    require(signatures(disk) == "ext4"
            and run("blkid", "-p", "-s", "TYPE", "-o", "value", disk) == "ext4"
            and run("blkid", "-p", "-s", "UUID", "-o", "value", disk) == uuid,
            "Game filesystem identity mismatch")
    require(run("blkid", "-c", "/dev/null", "-t", "UUID=" + uuid, "-o", "device") == disk,
            "Missing or duplicate game UUID")


def create_filesystem(disk, uuid):
    # A signature-free disk may still contain data. Read every byte before
    # formatting, then recheck the slot. Never force a mount or format.
    require(not run("lsblk", "-nro", "MOUNTPOINTS", disk), "Game disk in use")
    run("cmp", "-n", str(SIZE), "/dev/zero", disk)
    require(data_disk() == disk and not signatures(disk)
            and not run("lsblk", "-nro", "MOUNTPOINTS", disk), "Game disk changed")
    run("mkfs.ext4", "-U", uuid, "-L", "phantom-games", disk)
    run("udevadm", "settle")


def mount_entry(uuid):
    # Keep SSH recovery available if the disk goes missing. Runtime units
    # explicitly bind to the mount and re-probe its identity on each start.
    return f"UUID={uuid} {TARGET} ext4 defaults,nodev,nosuid,nofail 0 2"


def fstab_matches(text, uuid):
    entries = []
    for line in text.splitlines():
        fields = line.partition("#")[0].split()
        if len(fields) >= 2 and (fields[1] == str(TARGET) or fields[0] == "UUID=" + uuid):
            entries.append(line)
    require(not entries or entries == [mount_entry(uuid)], "Conflicting game mount entry")
    return bool(entries)


def check_mount(disk, uuid):
    require(run("lsblk", "-nro", "MOUNTPOINTS", disk) == str(TARGET)
            and run("findmnt", "-nro", "SOURCE", "--mountpoint", str(TARGET)) == disk
            and run("findmnt", "-nro", "UUID", "--mountpoint", str(TARGET)) == uuid,
            "Unexpected game mount")
    options = run("findmnt", "-nro", "OPTIONS", "--mountpoint", str(TARGET)).split(",")
    require({"rw", "nodev", "nosuid"}.issubset(options), "Unsafe game mount options")


def prepare_volume(identity):
    disk = data_disk()
    uuid = identity["volume"]
    record = STATE / "volume-uuid"
    text = FSTAB.read_text()
    configured = fstab_matches(text, uuid)
    if record.exists():
        require(record.read_text() == uuid + "\n", "Volume record changed")
    else:
        require(not configured and not (STATE / "bootstrap-complete").exists(), "Volume record lost")

    TARGET.mkdir(parents=True, exist_ok=True)
    require(TARGET.resolve() == TARGET, "Game mount path redirected")
    mounted = TARGET.is_mount()
    if not mounted:
        require(not any(TARGET.iterdir()) and not run("lsblk", "-nro", "MOUNTPOINTS", disk),
                "Mount would shadow data or reuse a mounted disk")

    # Attach-only and all post-format retries have no path to mkfs. The new
    # UUID is durable in identity.json before a first format is attempted.
    if identity["mode"] == "new" and not record.exists() and not mounted and not signatures(disk):
        create_filesystem(disk, uuid)
    verify_filesystem(disk, uuid)
    if not record.exists():
        write(record, uuid + "\n")
    if not configured:
        write(FSTAB, text.rstrip("\n") + "\n" + mount_entry(uuid) + "\n", 0o644)
    run("systemctl", "daemon-reload")
    if not mounted:
        run("mount", str(TARGET))
    check_mount(disk, uuid)


def check_volume(uuid):
    require((STATE / "volume-uuid").read_text() == uuid + "\n"
            and fstab_matches(FSTAB.read_text(), uuid), "Missing game mount record")
    disk = data_disk()
    verify_filesystem(disk, uuid)
    check_mount(disk, uuid)
