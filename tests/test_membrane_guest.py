"""Offline guest tests. Run python -B tests/test_membrane_guest.py on Windows or Linux."""
import json
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import call, patch

GUEST = Path(__file__).resolve().parents[1] / "provision" / "guest"
sys.path.insert(0, str(GUEST))
import membrane as guest
import storage


VOLUME = "ad9b8e2a-7cc6-41ce-a476-c9974bc703f7"
DISK = "/dev/sdb"
HOST = "192.168.247.1"
IP = "192.168.247.2"


def fake_write(path, text, mode=0o600):
    path.write_text(text)


class GuestTest(unittest.TestCase):
    def replace(self, obj, name, *args, **kwargs):
        context = patch.object(obj, name, *args, **kwargs)
        self.addCleanup(context.stop)
        return context.start()

    def setUp(self):
        folder = tempfile.TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        self.root = Path(folder.name).resolve()
        self.state = self.root / "state"
        self.state.mkdir()
        for obj in (guest, storage):
            self.replace(obj, "STATE", self.state)
            self.replace(obj, "write", fake_write)
        for attr in ("IDENTITY", "COMPLETE", "SLICE", "SEEDLESS", "NETPLAN", "MANIFEST", "FIREWALL"):
            self.replace(guest, attr, self.root / getattr(guest, attr).name)
        self.commands = self.replace(guest, "run")
        self.io = self.replace(storage, "run", return_value="")
        self.replace(subprocess, "check_output", side_effect=AssertionError("Unexpected command"))
        self.service = self.replace(subprocess, "run")

    def test_installed_services(self):
        bake = (GUEST / "bake.sh").read_text()
        self.assertIn("runtime=(docker.service docker.socket containerd.service wings.service)", bake)
        self.assertIn('systemctl --root=/ mask "${runtime[@]}"', bake)
        self.assertNotIn("--now", bake)
        self.assertIn("for service in containerd docker wings; do", bake)
        self.assertIn("BindsTo=var-lib-pelican-volumes.mount", bake)
        self.assertIn("After=phantom-firewall.service phantom-games.slice var-lib-pelican-volumes.mount", bake)
        self.assertIn("Before=containerd.service docker.service wings.service", bake)
        self.assertIn("chmod 440 /etc/sudoers.d/90-phantom", bake)
        self.assertNotIn("apt-get", bake)

    def test_efi_and_lockdown(self):
        files = {"fw_platform_size": "64", "lockdown": "none [integrity] confidentiality",
                 "cgroup.controllers": "memory pids cpu"}
        variables = {"SecureBoot": 1, "SetupMode": 0}
        self.replace(guest.platform, "freedesktop_os_release", return_value={"ID": "debian", "VERSION_ID": "13"})
        self.replace(Path, "read_text", lambda path: files[path.name])
        self.replace(Path, "read_bytes", lambda path: bytes(4) + bytes([variables[path.name.split("-")[0]]]))
        self.commands.side_effect = lambda cmd, *_: {"dpkg": "amd64", "systemd-detect-virt": "microsoft"}[cmd]
        guest.check_platform()
        for key in variables:
            with patch.dict(variables, {key: 1 - variables[key]}), self.assertRaises(RuntimeError):
                guest.check_platform()
        files["lockdown"] = "[none] integrity confidentiality"
        with self.assertRaises(RuntimeError):
            guest.check_platform()

    def test_management_route(self):
        route = {"dev": "eth0", "prefsrc": IP}
        default = {"dev": "eth0", "gateway": HOST}
        addresses = [{"local": IP, "prefixlen": 28}]
        link = {"flags": ["UP", "LOWER_UP"], "addr_info": addresses}
        self.commands.side_effect = lambda *args: json.dumps([
            route if "get" in args else default if "default" in args else link])
        self.replace(Path, "resolve", return_value=Path("hv_netvsc"))
        self.assertEqual("eth0", guest.check_network(HOST, IP))
        for host, address in [("127.0.0.1", "127.0.0.2"), (HOST, "192.168.247.3"), (IP, IP)]:
            with self.assertRaises(RuntimeError):
                guest.check_network(host, address)
        for entry, change in [(route, {"gateway": HOST}), (default, {"dev": "eth1"}),
                              (link, {"flags": ["UP"]}), (addresses[0], {"prefixlen": 24})]:
            with patch.dict(entry, change), self.assertRaises(RuntimeError):
                guest.check_network(HOST, IP)
        addresses.append({"local": "fe80::5", "prefixlen": 64})
        with self.assertRaises(RuntimeError):
            guest.check_network(HOST, IP)

    def test_memory_profiles_and_other_limits(self):
        files = {"cpu.max": "350000 100000", "pids.max": "4096"}
        self.replace(Path, "read_text", lambda path: files[path.name])
        for budget in (2048, 6144):
            files["memory.max"] = str(budget * 1024**2)
            guest.check_limits(str(budget))
            for key, value in [("memory.max", "4096"), ("pids.max", "max"), ("cpu.max", "400000 100000")]:
                with patch.dict(files, {key: value}), self.assertRaises(RuntimeError):
                    guest.check_limits(str(budget))

    def test_pin_and_argument_validation(self):
        self.replace(guest, "check_network", return_value="eth0")
        self.replace(guest, "digest", return_value="a" * 64)
        self.replace(Path, "read_text", lambda p: {"image-version": "0.1.0\n", "machine-id": "1" * 32,
                                                   "instance-id": "instance"}[p.name])
        args = [HOST, IP, "hyperv-scsi0-lun1", "0.1.0", "2048", "A" * 64]
        self.assertEqual(guest.parameters(*args)["mode"], "new")
        self.assertEqual(guest.parameters(*args, VOLUME)["mode"], "attach")
        for index, value in [(2, "sdb"), (3, "0.2.0"), (4, "8192"), (5, "b" * 64)]:
            bad = args.copy()
            bad[index] = value
            with self.assertRaises(RuntimeError):
                guest.parameters(*bad)
        for bad in ("", "invalid", "00000000-0000-0000-0000-000000000000"):
            with self.assertRaises((RuntimeError, ValueError)):
                guest.parameters(*args, bad)

    def test_hash_mismatch_before_storage(self):
        self.replace(guest, "check_platform")
        self.replace(guest, "manifest", return_value="different")
        guest.MANIFEST.write_text("approved")
        with self.assertRaisesRegex(RuntimeError, "guest files changed"):
            guest.activate([])
        self.commands.assert_not_called()
        self.io.assert_not_called()

    def test_enrollment_resume_and_drift(self):
        request = dict(gateway=HOST, guest=IP, nic="eth0", mode="new", volume=None, game="2048")
        self.replace(Path, "readlink", return_value=Path("/dev/null"))
        node = guest.enroll(request.copy())
        self.assertEqual(node, guest.enroll(request.copy()))
        attached = dict(node, mode="attach")
        self.assertEqual(attached, guest.enroll(attached.copy()))
        for change in [dict(nic="eth1"), dict(game="6144"), dict(mode="attach", volume=VOLUME)]:
            with self.assertRaises(RuntimeError):
                guest.enroll(dict(node, **change))
        guest.SLICE.write_text("MemoryMax=infinity")
        with self.assertRaises(RuntimeError):
            guest.enroll(request.copy())

    def test_seedless_requires_completed_matching_identity_and_avoids_service_changes(self):
        guest.MANIFEST.write_text("seal")
        guest.SEEDLESS.touch()
        guest.NETPLAN.touch()
        guest.IDENTITY.write_text("identity")
        self.replace(guest, "check_platform")
        self.replace(guest, "manifest", return_value="seal")
        self.replace(guest, "parameters")
        self.replace(guest, "enroll", return_value={"volume": VOLUME})
        self.replace(guest, "check_runtime")
        self.replace(guest.os, "geteuid", return_value=0, create=True)
        self.replace(guest.os, "umask")
        prepare = self.replace(guest, "prepare_volume")
        with self.assertRaisesRegex(RuntimeError, "Seedless activation"):
            guest.activate([])
        guest.COMPLETE.write_text("wrong")
        with self.assertRaisesRegex(RuntimeError, "Seedless activation"):
            guest.main("activate")
        self.service.assert_not_called()
        guest.COMPLETE.write_text(guest.digest(guest.IDENTITY) + "\n")
        self.commands.return_value = "systemd 2"
        with patch("builtins.print"):
            guest.main("activate")
        self.service.assert_not_called()
        prepare.assert_not_called()
        for command in self.commands.call_args_list:
            self.assertNotEqual(command.args[0], "cloud-init")
            if command.args[0] == "systemctl":
                self.assertEqual(command.args[1], "is-active")

    def test_incomplete_failure_masks_runtime(self):
        self.replace(guest.os, "geteuid", return_value=0, create=True)
        self.replace(guest.os, "umask")
        self.replace(guest, "activate", side_effect=RuntimeError("unverified"))
        with self.assertRaisesRegex(RuntimeError, "unverified"):
            guest.main("activate")
        self.service.assert_called_once_with(["systemctl", "mask", "--now", *reversed(guest.RUNTIME)], check=True)

    def test_first_activation_checks_before_unmask_and_defers_wings(self):
        guest.MANIFEST.write_text("approved")
        guest.IDENTITY.write_text("instance")
        guest.FIREWALL.write_text("live")
        events = []
        self.replace(guest, "check_platform")
        self.replace(guest, "manifest", return_value="approved")
        self.replace(guest, "parameters")
        self.replace(guest, "enroll", return_value={"volume": VOLUME, "game": "2048"})
        self.replace(guest, "firewall_rules", return_value="live")
        self.replace(guest, "check_limits", side_effect=lambda _: events.append("limits"))
        self.replace(guest, "prepare_volume", side_effect=lambda _: events.append("mount"))
        self.replace(guest, "check_runtime", side_effect=lambda: events.append("checked"))

        def command(*args):
            if args[0] == "cloud-init":
                return json.dumps(dict(status="done", datasource="nocloud", errors=[], recoverable_errors={}))
            if args[:2] == ("docker", "info"):
                return "systemd 2"
            if args[:2] == ("systemctl", "unmask"):
                events.append(args[2:])
            if args[0] == str(guest.BASE / "preflight"):
                events.append("preflight")
            return ""

        self.commands.side_effect = command
        with patch("builtins.print"):
            guest.activate([])
        self.assertEqual(events, ["limits", "mount", "checked", guest.RUNTIME[:-1], "preflight", ("wings.service",)])
        self.assertEqual(guest.COMPLETE.read_text(), guest.digest(guest.IDENTITY) + "\n")
        self.assertFalse(any("wings.service" in c.args and "unmask" not in c.args
                             for c in self.commands.call_args_list))

    def test_firewall_policy_and_bridge_filter_must_match(self):
        self.replace(guest, "check_identity", return_value={"game": "6144", "volume": VOLUME})
        self.replace(guest, "check_limits")
        self.replace(guest, "check_volume")
        guest.FIREWALL.write_text("expected\n")
        self.commands.side_effect = ["expected", "1", "changed", "expected", "0"]
        guest.check_runtime()
        for _ in range(2):
            with self.assertRaisesRegex(RuntimeError, "Firewall"):
                guest.check_runtime()

    def test_scsi_identity_survives_reversed_drive_names(self):
        self.replace(Path, "glob", return_value=[Path("sda")])
        self.replace(Path, "is_block_device", return_value=True)
        values = ["/dev/sdb1", "sdb", "3:0:0:0", "disk", "3:0:0:1", "137438953472", "/dev/sda"]
        self.io.side_effect = values
        self.assertEqual(storage.data_disk(), "/dev/sda")
        for index, bad in [(2, "3:0:0:1"), (3, "rom"), (4, "2:0:0:1"), (5, "4096"),
                           (6, "/dev/sda\n/dev/sda1")]:
            invalid = values.copy()
            invalid[index] = bad
            self.io.side_effect = invalid
            with self.assertRaises(RuntimeError):
                storage.data_disk()

    def test_mount_source_and_options(self):
        for device, options in [(DISK, "ro,nodev,nosuid"), (DISK, "rw,nodev"), ("/dev/sdc", "rw,nodev,nosuid")]:
            self.io.side_effect = [str(storage.TARGET), device, VOLUME, options]
            with self.assertRaises(RuntimeError):
                storage.check_mount(DISK, VOLUME)

    def volume_fixture(self):
        self.replace(storage, "TARGET", self.root / "volumes")
        self.replace(storage, "FSTAB", self.root / "fstab")
        storage.FSTAB.write_text("# existing mounts\n")
        self.replace(storage, "data_disk", return_value=DISK)
        self.replace(Path, "is_mount", return_value=False)
        self.replace(storage, "check_mount")

    def test_blank_and_wrong_uuid_recovery_never_formats(self):
        self.volume_fixture()
        node = dict(mode="attach", volume=VOLUME)
        for signature in ("", "ext4", "gpt"):
            self.io.side_effect = lambda cmd, *args: (signature if cmd == "wipefs" else
                                                    "ext4" if "TYPE" in args else "other" if cmd == "blkid" else "")
            with self.assertRaisesRegex(RuntimeError, "identity mismatch"):
                storage.prepare_volume(node)
        self.assertFalse((self.state / "volume-uuid").exists())
        self.assertFalse(any(c.args[0] in ("mkfs.ext4", "mount", "cmp") for c in self.io.call_args_list))

    def test_attach_verified_and_reject_duplicate_uuid(self):
        self.volume_fixture()

        def probe(cmd, *args):
            if cmd == "wipefs" or "TYPE" in args:
                return "ext4"
            if cmd == "blkid":
                return VOLUME if "UUID" in args else DISK
            return ""

        self.io.side_effect = probe
        node = dict(mode="attach", volume=VOLUME)
        storage.prepare_volume(node)
        self.assertEqual((self.state / "volume-uuid").read_text(), VOLUME + "\n")
        self.assertIn(storage.mount_entry(VOLUME), storage.FSTAB.read_text())
        self.io.assert_any_call("mount", str(storage.TARGET))
        self.assertFalse(any(c.args[0] == "mkfs.ext4" for c in self.io.call_args_list))
        self.io.side_effect = lambda cmd, *args: DISK + "\n/dev/sdc" if "device" in args else probe(cmd, *args)
        with self.assertRaisesRegex(RuntimeError, "duplicate"):
            storage.prepare_volume(node)

    def test_create_only_once_and_interrupt_after_format(self):
        self.volume_fixture()
        node = dict(mode="new", volume=VOLUME)
        fs = {"type": ""}

        def probe(cmd, *args):
            if cmd == "wipefs":
                return fs["type"]
            if cmd == "mkfs.ext4":
                fs["type"] = "ext4"
                raise InterruptedError()
            if cmd == "blkid":
                return "ext4" if "TYPE" in args else VOLUME if "UUID" in args else DISK
            return ""

        self.io.side_effect = probe
        with self.assertRaises(InterruptedError):
            storage.prepare_volume(node)
        storage.prepare_volume(node)
        storage.prepare_volume(node)
        self.assertEqual(storage.FSTAB.read_text().count(storage.mount_entry(VOLUME)), 1)
        fs["type"] = ""
        with self.assertRaisesRegex(RuntimeError, "identity mismatch"):
            storage.prepare_volume(node)
        commands = [c.args[0] for c in self.io.call_args_list]
        self.assertEqual(commands.count("mkfs.ext4"), 1)
        self.assertLess(commands.index("cmp"), commands.index("mkfs.ext4"))
        self.io.assert_any_call("cmp", "-n", "137438953472", "/dev/zero", DISK)

    def test_unknown_disk_content_or_lost_record_fails_closed(self):
        self.volume_fixture()
        node = dict(mode="new", volume=VOLUME)
        self.io.side_effect = ["", "", "", subprocess.CalledProcessError(1, "cmp")]
        with self.assertRaises(subprocess.CalledProcessError):
            storage.prepare_volume(node)
        self.assertEqual(self.io.call_args, call("cmp", "-n", "137438953472", "/dev/zero", DISK))
        (self.state / "bootstrap-complete").touch()
        with self.assertRaisesRegex(RuntimeError, "record lost"):
            storage.prepare_volume(node)
        self.assertFalse(any(c.args[0] == "mkfs.ext4" for c in self.io.call_args_list))

    def test_conflicting_mount_and_shadowed_files_rejected(self):
        self.volume_fixture()
        node = dict(mode="new", volume=VOLUME)
        storage.FSTAB.write_text(f"LABEL=other {storage.TARGET} ext4 defaults 0 2\n")
        with self.assertRaisesRegex(RuntimeError, "Conflicting"):
            storage.prepare_volume(node)
        storage.FSTAB.write_text("")
        storage.TARGET.mkdir()
        (storage.TARGET / "world").touch()
        with self.assertRaisesRegex(RuntimeError, "shadow"):
            storage.prepare_volume(node)
        self.io.assert_not_called()


if __name__ == "__main__":
    unittest.main()
