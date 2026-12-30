#!/usr/bin/python3
"""Quiesce the dedicated Paper node before the host requests guest shutdown."""
import json
import os
from pathlib import Path
import subprocess
import sys
import time
import uuid
from urllib.request import Request, build_opener, ProxyHandler
import yaml


def run(*args):
    return subprocess.check_output(args, text=True, timeout=30).strip()


def active_containers():
    return set(run("docker", "ps", "--format", "{{.Names}}").splitlines())


def drain():
    gateway, guest, nic = Path("/etc/phantom-tools/network").read_text().split()
    config = Path("/etc/pelican/config.yml")
    if not config.exists():
        if active_containers():
            raise RuntimeError("Unregistered workloads are active")
        return

    token = yaml.safe_load(config.read_text())["token"]
    client = build_opener(ProxyHandler({}))

    def api(path="", commands=None):
        payload = json.dumps({"commands": commands}).encode() if commands else None
        request = Request(f"http://{guest}:8080/api/servers{path}", data=payload,
                          headers={"Authorization": f"Bearer {token}", "Content-Type": "application/json"})
        with client.open(request, timeout=8) as response:
            if commands:
                if response.status != 204:
                    raise RuntimeError("Wings rejected console command")
            else:
                return json.load(response)

    def servers():
        items = api()
        if not isinstance(items, list):
            raise RuntimeError("Unexpected inventory")
        inventory = {}
        for item in items:
            identity = str(uuid.UUID(item["configuration"]["uuid"]))
            if identity in inventory:
                raise RuntimeError("Ambiguous inventory")
            inventory[identity] = item
        return inventory

    inventory = servers()
    initial = active_containers()
    if initial != {k for k, v in inventory.items() if v["state"] == "running"}:
        raise RuntimeError("Docker and Wings inventories disagree")
    for key, row in inventory.items():
        if row["state"] not in ("running", "offline"):
            raise RuntimeError("Workload is transitioning")
        if key in initial and row["configuration"]["egg"]["id"] != "5da37ef6-58da-4169-90a6-e683e1721247":
            raise RuntimeError("No configured graceful drain for this egg")
    for key in initial:
        api(f"/{key}/commands", ["save-all flush", "stop"])
    deadline = time.monotonic() + 120
    while time.monotonic() < deadline:
        current = servers()
        live = active_containers()
        if set(current) != set(inventory) or live - initial:
            raise RuntimeError("Workloads changed during drain")
        if not live and all(row["state"] == "offline" for row in current.values()):
            for key in initial:
                state = json.loads(run("docker", "inspect", "--format", "{{json .State}}", key))
                if state["Status"] != "exited" or state["ExitCode"] != 0 or state["OOMKilled"]:
                    raise RuntimeError("Clean container exit could not be confirmed")
            run("systemctl", "stop", "wings")
            if active_containers():
                run("systemctl", "start", "--no-block", "wings")
                raise RuntimeError("A workload appeared during drain")
            os.sync()
            return
        time.sleep(2)
    raise RuntimeError("Timed out waiting for Paper to save and exit")


if __name__ == "__main__":
    try:
        drain()
    except Exception:
        sys.exit("Graceful drain could not confirm a clean stop. VM shutdown must be aborted.")
