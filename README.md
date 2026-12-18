# Lipa ICT Automation Tools

![Status](https://img.shields.io/badge/Status-Active-success)
![Platforms](https://img.shields.io/badge/Platforms-Windows%20%7C%20macOS-blue)
![Languages](https://img.shields.io/badge/Languages-PowerShell%20%7C%20Bash-blue)

Automation scripts used by Lipa ICT for backup operations, endpoint
management, security, cloud administration, and device handover checks.

## Repository structure

Directories are grouped by capability rather than by a single customer,
product, or script name. This keeps the layout predictable as more scripts
and integrations are added.

```text
.
├── .vscode/
│   └── settings.json
├── backup/
│   └── BackupscriptLipa.ps1
├── checks/
│   ├── Lipa-Deploy.ps1
│   ├── Lipa-Handover-Check.ps1
│   ├── empty.txt
│   └── endpoint/
│       ├── Bootstrap.ps1
│       ├── Lipa.Endpoint.Data.psd1
│       ├── Lipa.Endpoint.psm1
│       └── tests/
├── cloud-services/
│   └── AvepointAccount.ps1
├── endpoint-management/
│   └── macos/
│       └── datto/
│           ├── Datto_macos_update.sh
│           └── MacOSAutoPatching.sh
├── security/
│   └── LipaBackupCredentials.ps1
└── README.md
```

### Directory conventions

- `backup/` contains data backup and restore automation.
- `checks/` contains setup, handover, validation, and reporting checks.
- `cloud-services/` contains scripts for cloud platforms and SaaS providers.
- `endpoint-management/` contains operating-system and device-management
  integrations. Vendor-specific scripts belong in a subdirectory such as
  `macos/datto/`.
- `security/` contains credential and access-management tooling.
- Use lowercase, descriptive directory names for new categories. Add a
  provider or platform subdirectory when a category needs to support multiple
  integrations.

## Scripts

### Secure SMTP credential generator

[`security/LipaBackupCredentials.ps1`](security/LipaBackupCredentials.ps1)
creates a DPAPI-protected XML credential file for the backup mail account.
The file is encrypted for the Windows user who creates it and must not be
committed to this repository.

Run PowerShell as an administrator:

```powershell
irm "https://raw.githubusercontent.com/LoreGrymonprezPXL/Lipa-Automation-Tools/refs/heads/main/security/LipaBackupCredentials.ps1" | iex
```

### Briljant backup

[`backup/BackupscriptLipa.ps1`](backup/BackupscriptLipa.ps1) mirrors
`C:\Briljant` to the configured network share using Robocopy. It decodes
Robocopy exit codes, maintains run logs, and sends an SMTP summary. Logs are
attached when warnings or failures occur.

The script expects the generated credential file at
`C:\BackupBriljant\SmtpCredential.xml` by default.

```powershell
irm "https://raw.githubusercontent.com/LoreGrymonprezPXL/Lipa-Automation-Tools/refs/heads/main/backup/BackupscriptLipa.ps1" | iex
```

Review the source and environment-specific configuration before running this
script in production.

### AvePoint account setup

[`cloud-services/AvepointAccount.ps1`](cloud-services/AvepointAccount.ps1)
creates and documents the Microsoft 365 account and licensing setup used for
AvePoint backups. It installs or imports the required Microsoft Graph modules
when needed.

```powershell
irm "https://raw.githubusercontent.com/LoreGrymonprezPXL/Lipa-Automation-Tools/refs/heads/main/cloud-services/AvepointAccount.ps1" | iex
```

### Windows handover check

[`checks/Lipa-Handover-Check.ps1`](checks/Lipa-Handover-Check.ps1) provides an
administrator menu for preparing, validating, and documenting new Windows
devices. It requests UAC elevation when needed and can run individual actions
or the complete workflow.

Review the requested actions before selecting the full workflow.
The Windows Update action uses PSWindowsUpdate when it is available and falls
back to the built-in Windows Update API; the fallback processes updates
individually so one failing update does not stop the rest. The SOS Lipa
presence check searches the public desktop, known-folder desktop paths and
local user-profile desktops, including common OneDrive redirections.
The automatic checks also report the detected vendor/model, required vendor
tools, pending Windows/driver updates, and Plug and Play device errors. Unknown
vendors are informational rather than failures. `-VerifyOnly` stays
read-only; in the normal workflow, `F` offers confirmed repairs for missing
vendor tools and pending updates.

### Windows endpoint provisioning

[`Lipa-Deploy.ps1`](Lipa-Deploy.ps1) reads
`%TEMP%\Lipa-Deploy\config.json` at startup. If that file does not exist, the
script creates a blank template there; fill it in before the next run, or have
the Autotask integration write it before starting the script. Values left
blank still fall back to the normal prompts. At startup, you can also paste
the complete JSON on one line, enter another JSON file's path, or press Enter
to load the Temp file. A different file can be selected with `-ConfigPath`.
For example:

```json
{
  "DeviceName": "ACME-PC01",
  "CustomerUser": "jane.doe",
  "CustomerPassword": "<use-a-protected-secret-source>",
  "AdminPassword": "<use-a-protected-secret-source>",
  "WindowsEdition": "Pro",
  "Language": "nl-nl",
  "AppsToInstall": ["Google.Chrome", "7zip.7zip"],
  "AppsToSkip": ["Mozilla.Firefox"],
  "InstallTrendMicro": false,
  "InstallOffice": true,
  "OfficeEdition": "Business",
  "Notes": "Autotask provisioning notes"
}
```

The supported `AppsToInstall` values are the winget IDs shown in the script
and their display names. `WindowsEdition` is recorded/compared only; this
script does not change Windows licensing or edition. A generic Trend Micro
agent installer is not available, so `InstallTrendMicro: true` produces an
explicit warning to use the customer-approved tenant installer. Protect
configuration files containing passwords and do not commit them.

The full workflow installs manufacturer-specific utilities, checks whether
the system disk can safely host a hidden 15 GB `UpdateReserve` partition, and
removes only a curated list of consumer Appx packages. The partition change
is skipped when BitLocker is active or cannot be verified, free space is
insufficient, or an existing reserve label is found. If a local customer
account is created, a one-time scheduled task runs the profile setup at that
account's next interactive sign-in. It does not configure AutoLogon or store
account passwords in Winlogon; per-user installs, desktop cleanup, the Lipa
helpdesk shortcut and Windows 11 taskbar settings are applied in that session.
Generated ticket reports contain account names, but never account passwords.

### Datto macOS management

The scripts in
[`endpoint-management/macos/datto/`](endpoint-management/macos/datto/) are
Bash scripts for Datto RMM:

- `Datto_macos_update.sh` is the recommended Datto component. It starts a
  short-lived job, then runs the update in the background as a one-time
  LaunchDaemon. It handles major upgrades, regular updates, AC power,
  disk space, concurrent Quick Jobs and restart notifications.
- `MacOSAutoPatching.sh` is an older alternative workflow. Do not deploy both
  scripts as scheduled jobs on the same device.

Deploy only `Datto_macos_update.sh` through Datto RMM with the required
environment variables and root permissions for the target devices. Keeping
the second file in the repository prevents accidental loss of the older
workflow, but it is not part of the recommended Datto policy.

The supported Lipa ICT baseline for this component is **macOS 12 Monterey and
newer**. Older versions are logged as `SKIP` and exit successfully to avoid
noisy Quick Job failures. Macs without a battery (such as iMacs) are treated as
AC-powered; a MacBook on battery starts its worker but waits for AC before
downloading or installing.

#### Datto verification guide

Run the components as `root` on a test Mac first. The update commands can
restart the device.

Check the device before running an update:

```bash
id -u
sw_vers -productVersion
uname -m
pmset -g batt
df -Pk /System/Volumes/Data
softwareupdate --list
```

`id -u` must return `0`. `softwareupdate --list` should show available updates
or report that no updates are available. AC power is checked by the worker;
the Quick Job does not fail just because a MacBook is on battery.

Run the full update workflow:

```bash
chmod 700 ./Datto_macos_update.sh
sudo ./Datto_macos_update.sh
```

The Datto job checks macOS support and free disk space. Apple Silicon also
requires a valid APFS volume-owner account and a masked password variable. The
background worker then:

1. Waits for AC power when the Mac has a battery, then downloads the newest
   compatible full installer from Apple's update catalog.
2. Asks the user to postpone the restart at most twice.
3. Starts `startosinstall`.
4. Falls back to normal `softwareupdate --install --all --restart` updates if
   no suitable major installer is available.

Important Datto variables include:

```text
ADMIN_USER=clientadmin
ADMIN_PASS=<masked-password>
MIN_FREE_GB=35
INSTALLER_VERSION=
RESTART_WARN_SEC=120
MAX_DEFERRALS=2
TEST_UI_ONLY=false
TEST_UI_TIMEOUT=15
TEST_LOW_DISK_MSG=true
TEST_NO_AC_MSG=true
TEST_NORMAL_RESTART_MSG=true
TEST_FORCED_RESTART_MSG=true
```

The script defaults `TEST_UI_ONLY` to `false`, so a Quick Job runs the update
workflow. Set `TEST_UI_ONLY=true` to show the UI test messages without
updating or restarting the Mac.

```bash
TEST_UI_ONLY=false
TEST_UI_TIMEOUT=120
```

As an extra force option from SSH or a QuickJob shell, run:

```bash
sudo ./Datto_macos_update.sh --test-ui
```

This test mode shows the low-storage, AC-power, normal restart and final
restart messages. It does not check for updates, download an installer, run
`startosinstall`, change the deferral counter or restart the Mac.

Set any individual `TEST_*_MSG` variable to `false` to hide that one test
message. All test variables are set directly in the script; no Datto command
line or SSH command is required.

Set `INSTALLER_VERSION` only when a fixed macOS version is required. On Apple
Silicon, `ADMIN_USER` must be a SecureToken/volume-owner account and
`ADMIN_PASS` must be configured as a masked Datto password variable.

The component is designed for Datto Quick Jobs and scheduled jobs. It must run
as `root`. Intel Macs do not require an update password; Apple Silicon Macs
require the credentials of a local APFS volume-owner account. The component
does not put the password in a command-line argument or ask the logged-in user
for it. Missing credentials fail pre-flight; invalid credentials are reported
by Apple's update installer in the worker log.

Monitor the full workflow:

```bash
sudo tail -f /var/log/lipa-macos-upgrade.log
sudo pgrep -af "softwareupdate|startosinstall"
```

The main exit codes are:

- `0`: the worker started, no action was needed, a duplicate was skipped, or
  an unsupported older macOS version was skipped
- `1`: the LaunchDaemon could not be started
- `2`: configuration or a pre-flight check failed

Detailed download, installer and restart status is written to
`/var/log/lipa-macos-upgrade.log`.

After the Mac restarts, verify the result:

```bash
sw_vers -productVersion
softwareupdate --list
sudo pgrep -af "softwareupdate|startosinstall"
```

## Safety and contribution notes

- Inspect scripts and environment-specific settings before using `irm | iex`
  or deploying through an RMM platform.
- Never commit passwords, credential XML files, API tokens, or generated logs.
- Keep new scripts in the most specific existing category. Create a new
  lowercase category only when the capability does not fit an existing one.
- Update this README's structure and script list whenever files are added,
  moved, or renamed.


## Windows 10/11 provisioning (Lipa-Deploy.ps1)

[`checks/Lipa-Deploy.ps1`](checks/Lipa-Deploy.ps1) interactively prepares a Windows target device, optionally installs selected software, performs an inventory, and generates customer and internal ticket notes. It is intended for a technician at the device, not for unattended deployment.

The two entrypoints share the runtime in
[`checks/endpoint/`](checks/endpoint/), while
[`Lipa.Endpoint.Data.psd1`](checks/endpoint/Lipa.Endpoint.Data.psd1) holds the
profiles, software catalogues and baseline settings. The scripts use one
run-context for action and check results, and generate consistent TXT, HTML
and JSON reports alongside the existing Autotask ticket text. The runtime
files must be present on `main` for the remote `irm | iex` bootstrap to work.
The same scripts and core tests support Windows PowerShell 5.1 and PowerShell
7:

```powershell
.\checks\endpoint\tests\Lipa.Endpoint.Tests.ps1
```

### Start on the target device

**Run as:** Sign in as `Clientadmin` and open **64-bit Windows PowerShell 5.1** or **PowerShell 7**. The script requests UAC elevation when needed.

**Launch:** Run this command to download and start the current approved version from `main`:

```powershell
irm "https://raw.githubusercontent.com/LoreGrymonprezPXL/Lipa-Automation-Tools/refs/heads/main/checks/Lipa-Deploy.ps1" | iex
```

This runs the current contents of `main`; review the approved script before execution.

**Dashboard:** On launch, the framed dashboard appears before deployment intake and remains open until you choose `Q`. No deployment action runs until selected. Choose `6` to open the separate Handover Check immediately without completing deployment intake.

| Choice | Action |
| --- | --- |
| 1 | Full setup: system baseline, selected modules, Windows Update and detected vendor update scans |
| 2 | Run only the software modules selected during intake |
| 3 | Run only the system baseline |
| 4 | Run only Windows updates and vendor update scans |
| 5 | Read-only audit and ticket report; no installation or configuration changes |
| 6 | Open the separate Handover Check for device validation and selective repairs |
| 7 | Create a ticket report from the current inventory |
| Q | Close the dashboard |

**Deployment intake:** For setup and report actions that require it, enter customer, ticket and computer details and choose whether to create the local end-user account. Select the needed software modules. Pressing Enter at the module prompt selects modules 1 and 2.

| Choice | Action |
| --- | --- |
| 1 | Chrome, Firefox and Acrobat Reader; offers Foxit Reader, 7-Zip and VLC |
| 2 | Installs Microsoft 365 Apps; does not sign in to a Microsoft 365 account |
| 3 | Belgian e-ID middleware and viewer |
| 4 | Removes the curated promotional-app list |
| 5 | Offers OpenVPN Connect; does not join an AD domain |
| 6 | Audit only; cannot be combined with configuration modules |

A normal setup also installs available Windows updates and launches detected HP/Dell tools for update scans. Review the scan results and technical note; this script does not install vendor drivers or firmware. Restart when the device name or Windows updates require it, then verify the result.

The deployment report also checks the hardware vendor/model, expected vendor
tools, pending Windows and driver updates, and devices reporting driver errors.
Missing required vendor tools and pending updates are reported as failures;
optional tools and unsupported vendors are informational.

The Handover Check remains separate. Its `F` action offers repairable warnings and failures so you can select only the items to fix. If its script is not beside Lipa-Deploy, the dashboard downloads it to a temporary file and removes it after use. If audit-only was selected during intake, baseline and update actions require explicit confirmation before making changes.

#### Reuse customer details and skip deployment stages

When running both scripts for the same device, pass the intake values to
Lipa-Deploy once. Values supplied on the command line are used as-is rather
than prompted again, and the dashboard's Handover Check receives the available
customer, ticket, end-user and hostname details. When launching Handover Check
separately, pass its existing `-CustomerName`, `-TicketNr`, `-CustomerUser`
and `-ExpectedHostname` parameters to reuse the same information.

```powershell
.\checks\Lipa-Deploy.ps1 -CustomerName "Klant" -CustomerAbbreviation "KLNT" `
  -TicketNumber "TICKET-123" -ComputerName "KLNT-PC01" -Modules 1,2
```

For a run where the colleague's script already handled intake, use
`-SkipIntake`. Missing customer/ticket values receive report-safe defaults,
the current computer name is retained, no local end-user account is created,
and no software modules are selected unless `-Modules` is supplied. The
dashboard remains interactive.

```powershell
.\checks\Lipa-Deploy.ps1 -SkipIntake -Modules 3 `
  -SkipBaseline -SkipWindowsUpdates -SkipVendorUpdateScans
```

The skip switches can also be used independently: `-SkipBaseline`,
`-SkipWindowsUpdates`, and `-SkipVendorUpdateScans`. The last switch skips the
HP/Dell vendor scan; those tools are scanned/opened for review and this script
does not install vendor drivers or firmware updates. The normal interactive
intake and dashboard workflow remains the default.

### Finish the end-user profile

The script performs setup in the elevated `Clientadmin` session. It can create the local end-user account, but does not switch to that account or prepare its Windows profile.

**After system setup:** Sign out of `Clientadmin`, then sign in once as the end user to create their Windows profile. Open a Microsoft 365 app and sign in interactively with the end user's work account. Office is installed by the script; the user's sign-in is not.

**SOS Lipa:** Put the SOS Lipa (Splashtop) executable on the end user's desktop using the approved Splashtop process, while signed in as that user. The separate download/move steps use the current user's Downloads and Desktop folders. This script does not install SOS Lipa; its `Helpdesk Lipa ICT` shortcut is a shared link to `https://www.lipa.be`.

Verify the end-user desktop, Microsoft 365 sign-in and required applications before handing over the device.

### Ticket notes and passwords

Both ticket blocks are saved to `C:\Temp\Lipa-Ticket-Output.txt`. The internal technical note contains local account passwords. Store them in Keeper, keep them out of the customer-facing note, then delete the output file and clear the clipboard if the blocks were copied. The script offers to remove its output file at the end; confirm cleanup after storing the passwords.

Separate endpoint TXT, HTML and JSON reports are also written to `C:\Temp`.
These reports contain the shared action/check summary and inventory metadata,
not the account passwords from the internal ticket block.
