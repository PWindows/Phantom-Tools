#!/usr/bin/python3
"""Offline image sealing, activation over pinned SSH and runtime start checks."""
import hashlib
import ipaddress
import json
import os
from pathlib import Path
import platform
import re
import subprocess
import sys
import uuid

# Executed with -I. Only load sibling code from the installed guest directory.
sys.path.insert(0, str(Path(__file__).resolve().parent))
from storage import STATE, check_volume, prepare_volume, require, run, write


BASE = Path("/usr/local/lib/phantom-tools")
UNITS = Path("/usr/lib/systemd/system")
LOCAL = Path("/etc/systemd/system")
WINGS = Path("/usr/local/bin/wings")
MANIFEST = STATE / "image.sha256"
IDENTITY = STATE / "identity.json"
COMPLETE = STATE / "bootstrap-complete"
SEEDLESS = Path("/etc/cloud/cloud-init.disabled")
NETPLAN = Path("/etc/netplan/50-cloud-init.yaml")
SLICE = LOCAL / "phantom-games.slice.d/memory.conf"
FIREWALL = Path("/run/phantom-firewall.rules")
RUNTIME = ("containerd.service", "docker.socket", "docker.service", "wings.service")


def digest(path):
    with path.open("rb") as stream:
        return hashlib.file_digest(stream, "sha256").hexdigest()


def manifest():
    # Rebuild the complete list rather than trusting paths from a local file.
    # The host-authenticated image supplies the trust anchor for this drift check.
    files = [
        STATE / "image-version", WINGS, BASE / "firewall", BASE / "preflight",
        Path("/usr/local/sbin/phantom-import-config"), Path("/usr/local/sbin/phantom-drain"),
        Path("/etc/docker/daemon.json"), Path("/etc/ssh/sshd_config.d/00-phantom.conf"),
        Path("/etc/sudoers.d/90-phantom"),
        UNITS / "phantom-games.slice", UNITS / "phantom-firewall.service", UNITS / "wings.service",
        *(BASE / "guest" / name for name in ("activate.sh", "bake.sh", "membrane.py", "storage.py")),
        *(LOCAL / (name + ".d/phantom.conf") for name in RUNTIME if name.endswith(".service")),
    ]
    for path in files:
        info = path.lstat()
        require(path.is_file() and not path.is_symlink() and info.st_uid == 0 and not info.st_mode & 0o022,
                f"Unsafe guest file {path}")
    return "".join(f"{digest(path)}  {path}\n" for path in files)


def check_platform():
    release = platform.freedesktop_os_release()
    require(release["ID"] == "debian" and release["VERSION_ID"] == "13"
            and run("dpkg", "--print-architecture") == "amd64"
            and run("systemd-detect-virt", "--vm") == "microsoft", "Requires Debian 13 amd64 on Hyper-V")
    efi = Path("/sys/firmware/efi")
    require((efi / "fw_platform_size").read_text().strip() == "64", "Requires 64-bit EFI")
    for variable, value in (("SecureBoot", 1), ("SetupMode", 0)):
        path = efi / "efivars" / (variable + "-8be4df61-93ca-11d2-aa0d-00e098032b8c")
        require(path.read_bytes()[4:] == bytes([value]), f"Unexpected EFI {variable}")
    require(re.search(r"\[(integrity|confidentiality)\]", Path("/sys/kernel/security/lockdown").read_text()),
            "Secure Boot lockdown missing")
    controllers = Path("/sys/fs/cgroup/cgroup.controllers").read_text().split()
    require({"cpu", "memory", "pids"}.issubset(controllers), "Missing cgroup v2 controllers")


def check_network(gateway, guest):
    host = ipaddress.IPv4Address(gateway)
    subnet = ipaddress.IPv4Network((host, 28), strict=False)
    require(any(subnet.subnet_of(ipaddress.IPv4Network(net))
                for net in ("10.0.0.0/8", "172.16.0.0/12", "192.168.0.0/16"))
            and host == subnet[1] and guest == str(subnet[2]), "Expected private /28 gateway and guest")
    route, = json.loads(run("ip", "-j", "route", "get", gateway))
    nic = route["dev"]
    require(re.fullmatch(r"[a-zA-Z0-9_.-]{1,15}", nic) and "gateway" not in route
            and route["prefsrc"] == guest, "Unexpected management route")
    default, = json.loads(run("ip", "-j", "-4", "route", "show", "default"))
    link, = json.loads(run("ip", "-j", "address", "show", "dev", nic))
    require(default["gateway"] == gateway and default["dev"] == nic and "LOWER_UP" in link["flags"]
            and [(a["local"], a["prefixlen"]) for a in link["addr_info"]] == [(guest, 28)]
            and Path("/sys/class/net", nic, "device/driver").resolve().name == "hv_netvsc",
            "Expected a single static management address on Hyper-V")
    return nic


def parameters(gateway, guest, disk, version, game, wings, *existing):
    require(disk == "hyperv-scsi0-lun1" and game in ("2048", "6144"), "Unexpected disk or memory profile")
    require((STATE / "image-version").read_text() == version + "\n"
            and re.fullmatch("[a-fA-F0-9]{64}", wings) and digest(WINGS) == wings.lower(),
            "Unexpected image version or Wings digest")
    require(len(existing) <= 1, "Too many volume arguments")
    if existing:
        volume = uuid.UUID(existing[0])
        require(volume.int and str(volume) == existing[0].lower(), "Invalid existing game UUID")
    machine = Path("/etc/machine-id").read_text().strip()
    instance = Path("/var/lib/cloud/data/instance-id").read_text().strip()
    require(re.fullmatch("[0-9a-f]{32}", machine) and int(machine, 16) and instance and instance != "iid-datasource-none",
            "Missing clone identity")
    return dict(gateway=gateway, guest=guest, nic=check_network(gateway, guest), disk=disk,
                version=version, game=game, wings=wings.lower(), machine=machine, instance=instance,
                hostKey=digest(Path("/etc/ssh/ssh_host_ed25519_key.pub")),
                mode="attach" if existing else "new", volume=str(volume) if existing else None)


def configuration(node):
    return {
        STATE / "network": f"{node['gateway']} {node['guest']} {node['nic']}\n",
        SLICE: f"[Slice]\nMemoryMax={node['game']}M\n",
    }


def check_identity():
    check_platform()
    require(MANIFEST.read_text() == manifest(), "Baked guest files changed")
    node = json.loads(IDENTITY.read_text())
    if COMPLETE.exists():
        require(COMPLETE.read_text() == digest(IDENTITY) + "\n", "Enrollment record changed")
    if SEEDLESS.exists():
        require(COMPLETE.exists() and NETPLAN.is_file(), "Missing seedless enrollment or Netplan settings")
    observed = parameters(node["gateway"], node["guest"], node["disk"], node["version"],
                          node["game"], node["wings"], node["volume"])
    require(node["mode"] in ("attach", "new") and node == dict(observed, mode=node["mode"]),
            "Clone identity changed")
    for path, text in configuration(node).items():
        require(path.read_text() == text, f"Unexpected settings at {path}")
    return node


def check_limits(game):
    path = Path("/sys/fs/cgroup/phantom.slice/phantom-games.slice")
    quota, period = map(int, (path / "cpu.max").read_text().split())
    require(quota * 100 == period * 350 and (path / "pids.max").read_text().strip() == "4096"
            and int((path / "memory.max").read_text()) == int(game) * 1024**2, "Game slice limits differ")


def firewall_rules():
    return run("nft", "-n", "-s", "list", "table", "inet", "phantom") + "\n"


def check_runtime():
    node = check_identity()
    check_volume(node["volume"])
    check_limits(node["game"])
    require(FIREWALL.read_text() == firewall_rules()
            and run("sysctl", "-n", "net.bridge.bridge-nf-call-iptables") == "1",
            "Firewall or bridge filtering changed")

def enroll(request):
    if IDENTITY.exists():
        node = json.loads(IDENTITY.read_text())
        if request["mode"] == "new":
            request["volume"] = node["volume"]
        elif node["mode"] == "new":
            # A host that recorded the UUID may tighten subsequent retries
            # to attach-only. Keep the original enrollment record immutable.
            node = dict(node, mode="attach")
        require(node == request, "Provisioning identity changed")
    else:
        for unit in RUNTIME:
            require((LOCAL / unit).readlink() == Path("/dev/null"), f"Expected masked {unit}")
        for path in (COMPLETE, STATE / "volume-uuid", STATE / "network", STATE / "node-uuid",
                     SLICE, Path("/etc/pelican/config.yml")):
            require(not path.exists(), f"Unmanaged installation at {path}")
        if request["mode"] == "new":
            request["volume"] = str(uuid.uuid4())
        write(IDENTITY, json.dumps(request, sort_keys=True) + "\n")
    require(str(uuid.UUID(request["volume"])) == request["volume"], "Invalid recorded game UUID")
    for path, text in configuration(request).items():
        if path.exists() or COMPLETE.exists():
            require(path.read_text() == text, f"Configuration drift at {path}")
        else:
            path.parent.mkdir(parents=True, exist_ok=True)
            write(path, text)
    return request


def activate(args):
    check_platform()
    require(MANIFEST.read_text() == manifest(), "Baked guest files changed")
    if SEEDLESS.exists():
        require(COMPLETE.exists() and COMPLETE.read_text() == digest(IDENTITY) + "\n"
                and NETPLAN.is_file(), "Seedless activation requires matching enrollment")
    else:
        cloud = json.loads(run("cloud-init", "status", "--format", "json"))
        require(cloud["status"] == "done" and cloud["datasource"] == "nocloud"
                and not cloud["errors"] and not cloud["recoverable_errors"], "Expected completed NoCloud seed")
    run("sshd", "-t")
    run("runuser", "-u", "phantom", "--", "sudo", "-n", "true")
    run("dockerd", "--validate", "--config-file=/etc/docker/daemon.json")
    node = enroll(parameters(*args))
    if COMPLETE.exists():
        # A retry on a registered machine is read-only. Never interrupt
        # running games, repair a mount, or start services behind drain's back.
        check_runtime()
        for unit in ("phantom-firewall.service", "phantom-games.slice", *RUNTIME[:-1]):
            run("systemctl", "is-active", "--quiet", unit)
    else:
        run("systemctl", "daemon-reload")
        run("systemctl", "start", "phantom-firewall.service", "phantom-games.slice")
        check_limits(node["game"])
        require(FIREWALL.read_text() == firewall_rules(), "Firewall rules changed")
        prepare_volume(node)
        check_runtime()
        # A resumed install can arrive after any of these calls. The service
        # guards also run when Docker is socket-activated or started at boot.
        run("systemctl", "unmask", *RUNTIME[:-1])
        run("systemctl", "enable", "--now", "phantom-firewall.service", *RUNTIME[:-1])
    require(run("docker", "info", "--format", "{{.CgroupDriver}} {{.CgroupVersion}}") == "systemd 2",
            "Docker requires systemd and cgroup v2")
    if not COMPLETE.exists():
        require(not run("docker", "ps", "-aq"), "Unexpected existing containers")
    run(str(BASE / "preflight"))
    if not COMPLETE.exists():
        run("systemctl", "unmask", "wings.service")
        write(COMPLETE, digest(IDENTITY) + "\n")
    print(node["volume"])


def main(action, *args):
    require(os.geteuid() == 0, "Requires root")
    os.umask(0o077)
    if action == "seal":
        require(not MANIFEST.exists() and not IDENTITY.exists(), "Image is already sealed")
        write(MANIFEST, manifest())
    elif action == "activate":
        try:
            activate(args)
        except BaseException:
            # Leave SSH and the independent firewall available for recovery.
            # A successful retry removes the masks. Never enable Wings here.
            if not COMPLETE.exists() and not (STATE / "node-uuid").exists():
                subprocess.run(["systemctl", "mask", "--now", *reversed(RUNTIME)], check=True)
            raise
    elif action == "firewall":
        check_identity()
        run(str(BASE / "firewall"))
        write(FIREWALL, firewall_rules())
    elif action == "check":
        check_runtime()
    else:
        raise ValueError("Invalid action")


if __name__ == "__main__":
    try:
        main(*sys.argv[1:])
    except (OSError, RuntimeError, ValueError, KeyError, subprocess.CalledProcessError) as error:
        sys.exit(f"Membrane guest check failed: {error}")
