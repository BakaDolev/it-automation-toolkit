# IT Automation Toolkit

A PowerShell-based IT administration framework for managing users, computers, and cloud resources across Active Directory, SCCM, Microsoft Entra ID, and Intune. Designed for Windows PowerShell 5.1.

Features an interactive console menu system with categorized tasks, secure credential storage (DPAPI), Microsoft Graph SDK integration, structured task logging, and a modular architecture where each task is a self-contained script.

---

## Features

### User Management
- **Babylon** — search AD users by employee ID, name, email, or phone (with CSV phone directory lookup)
- **Reset User Password** — reset AD passwords with policy enforcement
- **New User Setup** — provision new AD user accounts
- **Manage User Groups** — add/remove users from AD and cloud groups

### Computer Management
- **PC Information** — unified view of a computer across AD, SCCM, Entra, and Intune
- **Computer Name Finder** — look up computer names by employee ID across all directories
- **New NT Computer Setup** — provision and register new domain computers
- **Delete a Computer** — remove computer objects from AD, SCCM, and Entra in one operation
- **Remote Command** — run commands on remote machines via SCCM
- **Add Local Administrator** — grant local admin rights on domain computers

### Cloud & MDM
- **Autopilot Enrollment** — import devices via CSV, assign users, set names, add Entra groups
- **Computer MDM Deletion** — remove stale device objects from Azure AD / Entra
- **Sync Computer** — trigger Intune and SCCM policy sync on managed devices
- **Add Cloud Groups** — bulk-add computers to Entra security groups

### Utilities
- **BitLocker Checker** — verify encryption status across machines
- **BitLocker Key Retriever** — look up recovery keys from AD
- **Fix Ded Computer** — re-register disabled/offline computers across AD, SCCM, Entra, and Intune
- **Ded PC Sync Actions** — trigger SCCM client actions (policy, inventory, updates) on problem machines
- **Import Phone Numbers** — bulk-update AD phone attributes from CSV
- **Test tools** — dry-run versions of destructive operations

---

## Architecture

```
it-automation-toolkit/
├── main.ps1                # Entry point — menu system, credential management,
│                           # Graph/AD/SCCM connection handling, shared helpers
├── Tasks/                  # One script per task (self-contained functions)
│   ├── Babylon.ps1
│   ├── Reset-User-Password.ps1
│   ├── New-User-Setup.ps1
│   ├── Manage-User-Groups.ps1
│   ├── PC-Information.ps1
│   ├── Computer-Name-Finder.ps1
│   ├── New-NT-Computer-Setup.ps1
│   ├── Delete-a-Computer.ps1
│   ├── Remote-Command.ps1
│   ├── Add-Local-Administrator.ps1
│   ├── Autopilot-Enrollment.ps1
│   ├── Delete-AzureAD-Device.ps1
│   ├── Sync-Computer.ps1
│   ├── Add-Cloud-Groups.ps1
│   ├── Bitlocker-Checker.ps1
│   ├── Bitlocker-Key-Retriever.ps1
│   ├── Fix-Ded-Computer.ps1
│   ├── Ded-PC-Sync-Actions.ps1
│   ├── Import-Phone-Numbers.ps1
│   ├── Test-Fix-Ded-Computer.ps1
│   └── Test-Enrollment-Registry-Cleanup.ps1
├── Scripts/
│   ├── Install-Modules.ps1 # Downloads required Graph modules to Modules/
│   └── Install-RSAT.ps1    # Installs RSAT AD tools on Windows 10/11
└── Modules/                # Microsoft Graph SDK modules (gitignored, install via script)
```

### How It Works

`main.ps1` is the single entry point. On first run it:

1. **Bootstraps** TLS 1.2, module paths, and console settings
2. **Captures credentials** — admin username + password stored locally via DPAPI (`Export-Clixml`), plus SCCM site config
3. **Validates connections** — tests AD, SCCM, and optionally Microsoft Graph (interactive auth)
4. **Presents the menu** — categorized task list with keyboard navigation

Each task script exports a single `Invoke-*` function that `main.ps1` dot-sources and calls. Tasks use shared helpers from `main.ps1` for:
- Credential retrieval (`Get-AdminCredential`)
- Configuration access (`Get-AdminConfig`)
- Structured logging (`Write-AdminTaskLog`)
- Graph API calls (`Invoke-GraphApi`)
- SCCM remote script execution (`Invoke-SccmRunScript`)
- Console UI helpers (centered text, progress bars, task screens)

### Cloud Mode

Graph/Entra integration runs in three modes (set in `main.ps1`):
- **Off** — no cloud features, AD/SCCM only
- **Minimal** — Graph with read-only scopes (login + compliance checks)
- **Full** — Graph with write scopes (device deletion, group management — requires admin consent)

---

## Requirements

- **Windows PowerShell 5.1** (Desktop edition) — required for SCCM and RSAT compatibility
- **RSAT AD Tools** — install via `Scripts\Install-RSAT.ps1`
- **SCCM Console** — for SCCM-dependent tasks (remote commands, device sync)
- **Microsoft Graph modules** — install via `Scripts\Install-Modules.ps1`
- **Network access** to Active Directory domain controllers and SCCM site server

---

## Setup

### 1. Install prerequisites

```powershell
# Install RSAT Active Directory tools
.\Scripts\Install-RSAT.ps1

# Download Microsoft Graph SDK modules to the local Modules/ folder
.\Scripts\Install-Modules.ps1
```

### 2. Configure

Edit the following values in `main.ps1` to match your environment:

```powershell
# SCCM site server FQDN and site code
$Global:SccmSiteServer = 'sccm01.corp.example.com'
$Global:SccmSiteCode   = 'PS1'

# AD domain for credential prompts
$domain = 'YOURCOMPANY'
```

Update the target OU paths in task scripts that reference your AD structure (search for `$targetOU`).

### 3. Run

```powershell
.\main.ps1
```

First run prompts for admin credentials (stored locally via DPAPI) and SCCM connection details.

---

## Customization

This toolkit was built for a specific IT environment. To adapt it for yours:

1. **SCCM connection** — update the site server FQDN and site code in `main.ps1`
2. **AD structure** — update OU paths in task scripts (e.g., `Fix-Ded-Computer.ps1`, `Test-Fix-Ded-Computer.ps1`)
3. **UNC paths** — update any file server references (e.g., phone CSV path in `Babylon.ps1`)
4. **Computer naming** — adjust naming conventions in `Computer-Name-Finder.ps1` and `Autopilot-Enrollment.ps1` to match your scheme
5. **Cloud mode** — set `$Global:CloudMode` in `main.ps1` to `Off`, `Minimal`, or `Full`

---

## Logging

Every task writes structured log entries to `Logs\` with:
- Timestamp, task name, target, and result (OK / FAIL / Skip)
- Daily log rotation (`TaskLog_yyyy-MM-dd.log`)
- Destructive actions log full details for audit trail

---

## Tech Stack

- PowerShell 5.1 (Windows Desktop edition)
- Microsoft Graph SDK for PowerShell
- SCCM/ConfigMgr WMI provider
- Active Directory module (RSAT)
- Windows Autopilot Intune module
- DPAPI credential encryption

---

## License

MIT
