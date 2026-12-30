#!/usr/bin/python3
"""Import the Panel node JSON over stdin. Never print credential-bearing input."""
import json
import os
from pathlib import Path
import re
import subprocess
import sys
import tempfile
import uuid
import yaml


def import_config(expected_uuid):
    expected = str(uuid.UUID(expected_uuid))
    gateway, guest, nic = Path("/etc/phantom-tools/network").read_text().split()
    node = json.load(sys.stdin)
    if str(uuid.UUID(node["uuid"])) != expected:
        raise ValueError("Node identity mismatch")
    for field in ("token", "token_id"):
        if not isinstance(node[field], str) or not re.fullmatch(r"[A-Za-z0-9_.-]+", node[field]):
            raise ValueError("Invalid credential")
    # Only accept identity fields. All filesystem, network and service settings
    # come from this dedicated Linux node's configuration.
    config = {field: node[field] for field in ("uuid", "token_id", "token")}
    config.update({
        "debug": False,
        "remote": f"http://{gateway}:18080",
        "allowed_origins": ["http://127.0.0.1:18080"],
        "allow_cors_private_network": True,
        "ignore_panel_config_updates": True,
        "api": {"host": guest, "port": 8080, "ssl": {"enabled": False}},
        "system": {"data": "/var/lib/pelican/volumes", "sftp": {"bind_address": guest, "bind_port": 2022}},
        "docker": {"container_pid_limit": 512, "network": {"name": "pelican_nw", "network_mode": "pelican_nw",
                                                           "enable_icc": False, "IPv6": False}},
        "allowed_mounts": [],
    })
    dest = Path("/etc/pelican/config.yml")
    owner = Path("/etc/phantom-tools/node-uuid")
    if owner.exists() and owner.read_text().strip() != expected:
        raise RuntimeError("Node identity conflict")
    if dest.exists():
        if not owner.exists():
            raise RuntimeError("Unmanaged configuration")
        previous = yaml.safe_load(dest.read_text())
        if previous["uuid"] != expected:
            raise RuntimeError("Existing node identity differs")
        # Wings normalizes and expands this file at startup. Compare desired
        # fields recursively so its generated defaults do not trigger a restart.
        def matches(wanted, actual):
            if isinstance(wanted, dict):
                return isinstance(actual, dict) and all(matches(v, actual.get(k)) for k, v in wanted.items())
            return wanted == actual
        if matches(config, previous):
            subprocess.run(["systemctl", "enable", "--now", "wings"], check=True)
            return
        if subprocess.check_output(["docker", "ps", "-q"], timeout=15).strip():
            raise RuntimeError("Drain workloads before reconfiguration")
        backup = dest.with_suffix(".yml.previous")
        backup.write_bytes(dest.read_bytes())
        backup.chmod(0o600)
    owner.write_text(expected + "\n")
    with tempfile.NamedTemporaryFile(dir=dest.parent, mode="w", delete=False) as stream:
        yaml.safe_dump(config, stream, sort_keys=False)
        stream.flush()
        os.fsync(stream.fileno())
    os.replace(stream.name, dest)
    subprocess.run(["systemctl", "enable", "wings"], check=True)
    subprocess.run(["systemctl", "restart", "--no-block", "wings"], check=True)


if __name__ == "__main__":
    os.umask(0o077)
    try:
        import_config(sys.argv[1])
    except Exception:
        sys.exit("Node configuration import failed. Check the recorded UUID, ownership and workload state.")
