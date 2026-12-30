# Operator acceptance and rollback

These checks are pending. No result is implied. Use a disposable, authorized pilot for game tests. Record dates, results, and failures. Stop on an unexpected owner, identity, network conflict, or failed backup. Investigate before continuing.

## Before installation

- [ ] In a normal, non-elevated PowerShell, change to the directory containing `Phantom.ps1`. Host operations request UAC individually. Record `./Phantom.ps1 Doctor` output securely. Inspect paths, available resources, ports and owners, routes/NAT, and dependency drift. Preserve the existing Panel, Windows node, WSL distributions, volumes, and VMware resources.
- [ ] Run `./Install-Phantom.ps1 -Mode Existing -WhatIf`. Review the JSON paths and pending stages plus the WhatIf messages. Existing defaults to `C:\Users\isaac\Phantom-Panel` and `C:\Users\isaac\Phantom-Local` for Isaac. State is under `%ProgramData%\Phantom-Tools`. Confirm the displayed paths on this machine.
- [ ] Arrange a deliberate handover from the existing launcher. Back up and verify restoration of configuration and SQLite before integration. The installer reports a recovery copy under `%ProgramData%\Phantom-Tools\backups\<GUID>`. Protect it because it contains secrets. Validate restoration on an isolated copy.
- [ ] Run `./Install-Phantom.ps1 -Mode Existing` only after reviewing the plan. Hyper-V may require reboot. Follow the prompt and use `./Install-Phantom.ps1 -Resume`. Resolve errors before retrying. Integration requires the Panel stopped before adding the callback listener. Check `install.json` for completed stages. Do not edit it to bypass failures.

## Launcher and connectivity

- [ ] With the legacy launcher deliberately stopped, run `./Phantom.ps1 Start -Target Panel` in normal PowerShell. Expect `Panel ready at http://127.0.0.1:18080`. Run `./Phantom.ps1 Status -Target Panel` and inspect its JSON health and ownership. Check `./Phantom.ps1 Logs -Target Panel` for errors. Confirm browser login, queue and scheduler behavior, and no duplicate managed or unmanaged processes. Repeat Start and confirm no duplicates.
- [ ] From the host, verify `http://127.0.0.1:18080/up` returns HTTP 200 and unauthenticated `/api/remote/servers` with `Accept: application/json` returns 401. Confirm the guest callback endpoint accepts only the intended guest and remote API paths, and rejects host/non-guest requests. Test authenticated callbacks and browser console separately.
- [ ] Run `./Phantom.ps1 Start -Target VM`, then `./Phantom.ps1 Status`. A provisioned, reachable guest with Wings running reports `Guest online. Wings active`. If the Panel is offline, status can report `Waiting for Panel`. Check `./Phantom.ps1 Logs -Target VM`, guest systemd logs, Docker and the persistent volume mount. Verify recovery when Panel becomes available.
- [ ] Test each targeted stop and start. Stopping Panel must leave VM running, and stopping VM must leave Panel running. Verify graceful game drain before VM shutdown. Treat a drain timeout as a failed check and leave the VM running. Test `./Phantom.ps1 Restart`, crash recovery and a host reboot. Confirm nothing starts automatically at boot or sign-in.
- [ ] Confirm actual guest/gateway addresses in protected `node.json`, their routes and bindings, and no unintended LAN or IPv6 exposure of Panel callback, SSH, Wings, SFTP or game ports. Preserve unrelated NATs. Verify legacy loopback port 25565 and the guest allocation independently.

## Game and recovery validation

- [ ] Manually create the pilot server using the stock Paper egg, configure `USER_AGENT`, and personally review and accept the EULA if appropriate. Nothing here accepts it automatically. Verify allocation, startup, actual client join, browser console and SFTP.
- [ ] In an authorized disposable environment, run two Paper servers. Verify cross-access denial, CPU/RAM/PID limits and restricted outbound access. Stop and restart them, verify world persistence, then back up and restore a world and confirm it loads. Measure cold/warm startup, p95/p99 tick time and save pauses before making performance claims.
- [ ] Exercise interrupted installation and resume, repeat installation/adoption, and verify backup restoration. Record failures and keep the pilot private until all required checks pass.

## Rollback

- [ ] Stop games gracefully and use `./Phantom.ps1 Stop`. Investigate any refusal or timeout. Do not kill processes by name or remove unidentified resources. Keep logs and the protected state for diagnosis.
- [ ] Identify installer-owned changes by recorded VM ID, network, firewall rules, files and node UUID before removing any. Preserve unrelated switches/NATs, the legacy Windows node, `C:\Users\isaac\Phantom-Local\volumes`, the Phantom-Membrane distribution and its VHDX. No automatic uninstall is provided. Remove only positively identified resources after confirming their ownership and need.
- [ ] If restoring the existing Panel, stop its services first. Restore the selected verified configuration and consistent SQLite backup to their original paths only after checking the backup and accounting for changes since it was taken. Restoring a database discards later changes. Validate the restored copy, then use the existing `C:\Users\isaac\Phantom-Local` launcher and verify login and existing workloads. Keep the rollback copy protected.
