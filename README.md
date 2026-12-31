# Phantom Tools

Run Phantom Panel on Windows with a private Pelican Wings node in a Generation 2 Hyper-V VM. Use a signed Debian 13 Membrane image or the legacy Ubuntu 24.04 installation path. Each game runs in its own Docker container.

**Pilot status.** Validate each image and host before deployment. See [Acceptance and rollback](docs/Acceptance.md).

## Signed Membrane images

Install GnuPG and OpenSSH. Import the reviewed public key and obtain the full signer fingerprint and manifest SHA-256 through a trusted channel. Keep the signed manifest, detached signature, inventory and compressed VHDX together in a private directory. Supply the image selection on the first installation, including when starting with just the Panel stage.

```powershell
$image = @{
    ImageDirectory = 'D:\Releases\Membrane'
    ManifestSha256 = $approvedHash
    SignerFingerprint = $trustedFingerprint
    MemoryProfile = 'Dynamic'
}
.\Install-Phantom.ps1 -Mode Existing @image -WhatIf
.\Install-Phantom.ps1 -Mode Existing @image
```

Use `-Resume` without additional image parameters. Static memory defaults to 8 GiB with a 6144 MiB game budget. Dynamic memory uses a 2 GiB minimum, 4 GiB startup, 8 GiB maximum and a fixed 2048 MiB game budget. Allow for Wings overhead and native memory when choosing each game's allocation and heap.

For an existing Ubuntu node, drain games, verify independent world backups and record the UUID of the mounted game filesystem. Keep the Panel running. Use `.\Switch-PhantomImage.ps1 @image -VolumeUuid $gameUuid` with the verified UUID. Resume an interrupted switch with `.\Switch-PhantomImage.ps1 -Resume`. The switch preserves the data disk, replaces the system disk, enrolls a separate guest identity and removes the seed drive. Verify the world, backups, networking and a seedless reboot before using the irreversible `-RetirePreviousDisk` switch. Keep the recovery files private.

## Existing installation

Use a normal 64-bit PowerShell session in this checkout. Review paths, version drift, listener ownership, routes and free resources first.

```powershell
.\Phantom.ps1 Doctor
.\Install-Phantom.ps1 -Mode Existing -WhatIf
.\Install-Phantom.ps1 -Mode Existing -Stage Panel
```

Existing mode uses `%USERPROFILE%\Phantom-Panel` and `%USERPROFILE%\Phantom-Local`. It checks the production settings and Composer lock, then copies configuration and backs up SQLite with its online backup API. It restores into a disposable database and checks integrity. No database migrations, package updates, key generation, source resets or legacy server migration occur in this mode.

The reviewed nginx layout is in `templates/phantom.conf`. Unexpected differences stop installation. Review any intentional local changes before updating the template. The guest listener is generated separately, leaving the original file intact. Preserve the old launcher and stop it deliberately before using the new one. Unmanaged processes or conflicting listeners block takeover.

```powershell
.\Phantom.ps1 Start -Target Panel
.\Phantom.ps1 Status -Target Panel
.\Phantom.ps1 Logs -Target Panel -Tail 20
.\Phantom.ps1 Stop -Target Panel
```

Open [the local Panel](http://127.0.0.1:18080). Readiness requires HTTP 200 from `/up`, 401 from the unauthenticated remote servers API, the expected owners of the loopback listeners, and fresh scheduler and queue heartbeats. Allow up to 150 seconds for the first scheduled check. The supervisor permits three launch attempts per role in five minutes. Inspect logs before retrying a failed start.

## Continue to Hyper-V

```powershell
.\Install-Phantom.ps1 -Resume
```

A full `-Mode Existing` run also advances through the remaining stages. To advance one stage at a time, combine `-Resume` with `-Stage HyperV`, `VM`, `Integration` or `Validate` in order. Windows requests elevation for host operations. If Hyper-V requires a reboot, save work, restart Windows manually, then run `-Resume` again. No automatic boot or sign-in task is installed.

The VM uses four vCPUs, Generation 2 Secure Boot and dynamic 40 GiB system and 128 GiB data disks. The default root is `D:\Phantom` when D exists and `C:\Phantom` otherwise. Use `-InstallRoot` on the first install to change this. Monitor free space as disks and images grow. The default node advertises 32 GiB of game storage and 350% CPU.

Without an image selection the installer verifies Ubuntu's [signed image manifest](https://cloud-images.ubuntu.com/noble/current/) and checks the conversion tool against its release digest. Both installation paths pin the VM's SSH host key before sending credentials. Keep the CIDATA seed and all keys private.

The internal switch uses 192.168.247.0/28 by default, with .1 for the host and .2 for the guest. The installer checks for collisions and records the selected addresses in `node.json`. It refuses incompatible existing WinNAT networks. See [Microsoft's NAT guidance](https://learn.microsoft.com/en-us/windows-server/virtualization/hyper-v/setup-nat-network). No port forwarding is required.

Stop the Panel before the first Integration stage. It takes another backup, enables the guest-only callback on the internal adapter, starts the Panel, and registers a separate private node. The remote path uses FastCGI 18086. The regular Panel uses 18083 through 18085. The guest uses Wings 8080 and SFTP 2022. Only the specified host should reach those ports. Stock [Paper YAML](https://github.com/pelican-eggs/minecraft/blob/47a5176e3cd6c32655142135ed4e234d2a36a1fc/java/paper/egg-paper.yaml) is checksum-pinned. Allocations 25565 and 25566 belong to the guest IP.

## On-demand controls

```powershell
.\Phantom.ps1 Start
.\Phantom.ps1 Start -Target VM
.\Phantom.ps1 Status
.\Phantom.ps1 Logs
.\Phantom.ps1 Restart
.\Phantom.ps1 Stop -Target VM
.\Phantom.ps1 Stop
```

The default target is All. Start waits for Panel readiness before booting the VM. VM-only start can wait for Panel connectivity through Wings' systemd retry policy. A targeted stop leaves the other target running. All stops games through Wings before requesting guest shutdown, then drains the queue and stops the scheduler, nginx and CGI. Windows PHP processes without POSIX signal handling are terminated by verified process handle after their work drains. A timeout or identity conflict aborts the operation. Check status before retrying.

Manually create each server, set positive CPU, memory and disk limits, configure Paper's `USER_AGENT` and review the EULA yourself. The guest applies an aggregate cgroup budget and a 512 PID limit per container. Keep privileged mode, extra mounts, Docker socket access and host networking disabled. Confirm the restrictions with two disposable games before hosting anything valuable.

## Fresh installation on a separate PC

Use a Hyper-V-capable Windows 10 (1809 / build 17763+) or Windows 11 x64 edition (Pro, Pro for Workstations, Pro Education, Education, Enterprise, Enterprise LTSC, Enterprise multi-session, or IoT Enterprise, including N and Evaluation variants; Home, S mode, and SE are excluded) with Git access to `PWindows/Phantom-Panel`. Choose one mode per state directory.

```powershell
.\Install-Phantom.ps1 -Mode Fresh -WhatIf
.\Install-Phantom.ps1 -Mode Fresh
```

If Visual C++ or OpenSSH setup requires elevation, run `.\Install-Phantom.ps1 -Resume -Stage Panel` from an elevated shell for prerequisites, then resume from an ordinary shell. The Fresh build pins the first resolved main commit, verifies [package hashes](templates/fresh-packages.json), uses the Composer and Yarn locks and prompts for the first administrator through Artisan. A mismatched ownership marker, package or commit stops the build.

## State and tests

Protected state lives in `%ProgramData%\Phantom-Tools`. Keep `install.json`, backups, VM ownership records, SSH material and logs on the host. Keep the legacy Windows node, WSL distribution, VHDX and volumes intact. The recovery procedure is in the [operator checklist](docs/Acceptance.md).

Run Pester 5.7.1 and PSScriptAnalyzer on Windows. Guest tests require Python 3 with PyYAML, Bash and PHP with SQLite3. No integration secrets are required for the offline tests.

```powershell
Invoke-Pester .\tests -CI
Get-ChildItem -Recurse -Include *.ps1,*.psm1 | ForEach-Object { Invoke-ScriptAnalyzer -Path $_.FullName -Severity Error }
python -B tests/guest_checks.py
php tests/sqlite.php
```
