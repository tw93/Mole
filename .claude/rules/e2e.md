---
paths:
  - "scripts/e2e_windows.py"
  - "tests/e2e_harness_test.py"
---

# Windows e2e rules (Mole CLI (Windows))

Moved verbatim from the "Windows e2e" section of `AGENTS.md` on 2026-12-04, with machine connection details replaced by neutral wording.

`scripts/e2e_windows.py` runs on the maintainer's Mac and drives a real PC over SSH with a real terminal (`ssh -tt`, ConPTY on the PC): it deploys this checkout's HEAD with Go tools cross-built for the PC into a temporary folder, installs WinMerge's per-user setup after checking its GitHub digest and Authenticode signature, launches it, uninstalls it through `mo uninstall` by searching and selecting it, deletes the setup file from `mo analyze`, and runs every other command read-only. The PC's own Mole install is not touched. It refuses a PC that already has WinMerge or its settings, and writes `%LOCALAPPDATA%\mole-e2e\fixture.json` before installing so `--cleanup` removes only a fixture a failed run left. What its first runs found is in [development pitfalls](../../docs/development-pitfalls.md#cmd-launchers-and-powershell-binding).

- Preflight pins a full source commit; both the PowerShell files and Go binaries come from that commit's archive, never a mixture with uncommitted Go files. A failed prerequisite blocks dependent installation or mutation even with `--keep-going`; only independent checks may continue. `tests/e2e_harness_test.py` exercises these boundaries with mocks and runs in Validation, without SSH or a real install.
- One-time PC setup, in an administrator PowerShell: `Add-WindowsCapability -Online -Name OpenSSH.Server~~~~0.0.1.0`, `Set-Service sshd -StartupType Automatic`, `Start-Service sshd`, and append the public key of the e2e identity (`--identity`, default `DEFAULT_KEY` in `scripts/e2e_windows.py`) to `C:\ProgramData\ssh\administrators_authorized_keys` (ACL: Administrators and SYSTEM only). The built-in firewall rule covers only Private networks; add an inbound TCP 22 rule scoped with `-RemoteAddress` to the Mac's subnet instead of opening Public networks.
- Existing cmd.exe and PowerShell SSH default shells are supported; do not change the host shell for acceptance.
- The SSH session of an administrator holds an elevated token, so uninstallers that request elevation (WinMerge's does) run without a UAC prompt; the same uninstaller started from a normal desktop session waits on UAC.
- Run `scripts/e2e_windows.py --host user@address` on the Windows VM (its inbound rule scoped to the VM's host-only network) and on an x64 test PC before a release. Transcripts and `report.json` land in `~/Library/Logs/mole-e2e/windows-<run>/` on the Mac.
