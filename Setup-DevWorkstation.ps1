<#
.SYNOPSIS
    Provision a Windows 11 development workstation with persistent developer settings.

.DESCRIPTION
    Configures a Windows 11 machine that *you own* for software development.
    Settings survive reboots; a startup scheduled task re-applies the registry
    and feature settings in case Windows Update reverts them. Idempotent: safe
    to re-run. Logs to %ProgramData%\DevWorkstation\setup.log.

    Run from an elevated PowerShell window, or double-click and let it
    self-elevate.

.PARAMETER SkipFeatures
    Skip enabling WSL / VM Platform / Hyper-V / Windows Sandbox / OpenSSH.

.PARAMETER SkipTools
    Skip installing winget dev tools (git, vscode, etc.).

.PARAMETER SkipRDP
    Skip enabling Remote Desktop.

.PARAMETER SkipSSHServer
    Skip installing/starting the built-in OpenSSH server.

.PARAMETER SkipDefenderExclusions
    Skip adding Windows Defender exclusions for dev folders.

.PARAMETER SkipScheduledTask
    Skip registering the startup re-apply task.

.PARAMETER EnableKernelDevMode
    Configure for kernel-mode driver dev / DMA testing on YOUR OWN hardware:
    enables test signing, disables VBS / HVCI / Memory Integrity / Credential
    Guard, enables the kernel debugger. Lowers security posture substantially -
    appropriate for a dev/research box, not a daily driver. Requires reboot.
    Installs WinDbg + Sysinternals as additional tools.

.PARAMETER DisableHypervisor
    Sets bcdedit hypervisorlaunchtype=off. Required for some raw PCIe DMA
    scenarios where the hypervisor's IOMMU isolation interferes. BREAKS WSL2,
    Hyper-V VMs, Windows Sandbox, Credential Guard, and Memory Integrity.
    Pair with -EnableKernelDevMode. Requires reboot.

.PARAMETER AllowClaudeAccess
    Add Claude's SSH public key to administrators_authorized_keys so the
    assistant can ssh in over the tailnet for remote dev help. Requires
    OpenSSH server to be installed (i.e. do NOT also pass -SkipSSHServer).

.PARAMETER Verify
    Re-apply key settings non-interactively. Used by the scheduled task.

.EXAMPLE
    .\Setup-DevWorkstation.ps1

.EXAMPLE
    .\Setup-DevWorkstation.ps1 -SkipRDP -SkipSSHServer

.EXAMPLE
    # DMA / kernel-driver dev workstation WITH virtualization (Hyper-V, WSL2, Docker):
    .\Setup-DevWorkstation.ps1 -EnableKernelDevMode

.EXAMPLE
    # DMA workstation, hypervisor OFF (rare - only for raw-DMA frameworks that
    # explicitly require it; breaks WSL2/Hyper-V/Docker/Sandbox):
    .\Setup-DevWorkstation.ps1 -EnableKernelDevMode -DisableHypervisor
#>

[CmdletBinding()]
param(
    [switch]$SkipFeatures,
    [switch]$SkipTools,
    [switch]$SkipRDP,
    [switch]$SkipSSHServer,
    [switch]$SkipDefenderExclusions,
    [switch]$SkipScheduledTask,
    [switch]$EnableKernelDevMode,
    [switch]$DisableHypervisor,
    [switch]$AllowClaudeAccess,
    [switch]$Verify
)

# Best-effort provisioning: log warnings, keep going. Critical operations use
# explicit -ErrorAction Stop inside try/catch blocks below.
$ErrorActionPreference = 'Continue'

# ---------------------------------------------------------------------------
# Self-elevate if not running as Administrator
# ---------------------------------------------------------------------------
$principal = New-Object Security.Principal.WindowsPrincipal(
    [Security.Principal.WindowsIdentity]::GetCurrent())
if (-not $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
    if ([string]::IsNullOrWhiteSpace($PSCommandPath)) {
        Write-Host 'ERROR: cannot self-elevate when running without a backing file.' -ForegroundColor Red
        Write-Host 'Save the script to disk first, or run via Install-DevWorkstation.ps1 bootstrap.' -ForegroundColor Red
        exit 1
    }
    Write-Host 'Not elevated - relaunching as Administrator...' -ForegroundColor Yellow
    $argList = @('-NoProfile','-ExecutionPolicy','Bypass','-File',"`"$PSCommandPath`"")
    foreach ($p in $PSBoundParameters.GetEnumerator()) {
        if ($p.Value -is [switch] -and $p.Value.IsPresent) { $argList += "-$($p.Key)" }
    }
    Start-Process -FilePath 'powershell.exe' -ArgumentList $argList -Verb RunAs
    exit
}

# ---------------------------------------------------------------------------
# Logging
# ---------------------------------------------------------------------------
$logDir  = Join-Path $env:ProgramData 'DevWorkstation'
$logFile = Join-Path $logDir 'setup.log'
if (-not (Test-Path $logDir)) { New-Item -ItemType Directory -Path $logDir -Force | Out-Null }

function Write-Log {
    param([string]$Message, [string]$Level = 'INFO')
    $ts   = (Get-Date).ToString('yyyy-MM-dd HH:mm:ss')
    $line = "$ts [$Level] $Message"
    Add-Content -Path $logFile -Value $line
    $color = switch ($Level) {
        'WARN'  { 'Yellow' }
        'ERROR' { 'Red' }
        'OK'    { 'Green' }
        default { 'Cyan' }
    }
    Write-Host $line -ForegroundColor $color
}

Write-Log "=== Setup-DevWorkstation starting (verify=$($Verify.IsPresent)) ==="
Write-Log "User: $env:USERNAME on $env:COMPUTERNAME"
Write-Log "PowerShell: $($PSVersionTable.PSVersion)"
$os = Get-CimInstance Win32_OperatingSystem
Write-Log "OS: $($os.Caption) Build $($os.BuildNumber)"

# ---------------------------------------------------------------------------
# Helper: idempotent registry set
# ---------------------------------------------------------------------------
function Set-RegistryValue {
    param(
        [Parameter(Mandatory)] [string]$Path,
        [Parameter(Mandatory)] [string]$Name,
        [Parameter(Mandatory)] $Value,
        [ValidateSet('DWord','String','ExpandString','MultiString','QWord','Binary')]
        [string]$Type = 'DWord'
    )
    if (-not (Test-Path $Path)) { New-Item -Path $Path -Force | Out-Null }
    $current = (Get-ItemProperty -Path $Path -Name $Name -ErrorAction SilentlyContinue).$Name
    if ($current -ne $Value) {
        New-ItemProperty -Path $Path -Name $Name -Value $Value -PropertyType $Type -Force | Out-Null
        Write-Log "Set $Path\$Name = $Value" 'OK'
    } else {
        Write-Log "Already set: $Path\$Name = $Value"
    }
}

# ---------------------------------------------------------------------------
# Developer Mode (sideload signed apps, allow dev without dev license)
# ---------------------------------------------------------------------------
Write-Log '--- Developer Mode ---'
$devKey = 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\AppModelUnlock'
Set-RegistryValue -Path $devKey -Name 'AllowDevelopmentWithoutDevLicense' -Value 1
Set-RegistryValue -Path $devKey -Name 'AllowAllTrustedApps'               -Value 1

# ---------------------------------------------------------------------------
# PowerShell execution policy (machine-wide RemoteSigned)
# ---------------------------------------------------------------------------
Write-Log '--- PowerShell Execution Policy ---'
try {
    Set-ExecutionPolicy -Scope LocalMachine -ExecutionPolicy RemoteSigned -Force -ErrorAction Stop
    Write-Log "ExecutionPolicy LocalMachine = $(Get-ExecutionPolicy -Scope LocalMachine)" 'OK'
} catch {
    # A higher-scope policy (MachinePolicy/UserPolicy via GPO, or Process scope
    # from the bootstrap) overrides LocalMachine. Not fatal - keep running under
    # whatever the effective policy is.
    Write-Log "LocalMachine policy override (not fatal): $($_.Exception.Message)" 'WARN'
    Write-Log "Effective policy: $(Get-ExecutionPolicy)" 'WARN'
}

# ---------------------------------------------------------------------------
# Long paths
# ---------------------------------------------------------------------------
Write-Log '--- Long path support ---'
Set-RegistryValue -Path 'HKLM:\SYSTEM\CurrentControlSet\Control\FileSystem' `
                  -Name 'LongPathsEnabled' -Value 1

# ---------------------------------------------------------------------------
# Explorer dev-friendly defaults (CurrentUser)
# ---------------------------------------------------------------------------
Write-Log '--- Explorer defaults ---'
$exp = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Explorer\Advanced'
Set-RegistryValue -Path $exp -Name 'HideFileExt'     -Value 0   # show extensions
Set-RegistryValue -Path $exp -Name 'Hidden'          -Value 1   # show hidden
Set-RegistryValue -Path $exp -Name 'ShowSuperHidden' -Value 0   # keep OS files hidden

# ---------------------------------------------------------------------------
# Optional Features (WSL, VM Platform, Hyper-V, Sandbox, OpenSSH client)
# ---------------------------------------------------------------------------
if (-not $SkipFeatures) {
    Write-Log '--- Windows optional features ---'

    # Firmware virtualization sanity check (VT-x / AMD-V)
    try {
        $cpu = Get-CimInstance Win32_Processor -ErrorAction Stop | Select-Object -First 1
        if (-not $cpu.VirtualizationFirmwareEnabled) {
            Write-Log 'WARNING: CPU virtualization (VT-x / AMD-V / SVM) is NOT enabled in BIOS.' 'WARN'
            Write-Log '         Hyper-V / WSL2 / Docker / VMware will not work until you' 'WARN'
            Write-Log '         reboot into BIOS/UEFI and enable Intel VT-x or AMD-V/SVM.' 'WARN'
        } else {
            Write-Log "CPU virtualization (VT-x/AMD-V) enabled in firmware: $($cpu.Name)" 'OK'
        }
        if ($cpu.SecondLevelAddressTranslationExtensions) {
            Write-Log 'SLAT (EPT/NPT) supported - required for Hyper-V and nested virtualization.' 'OK'
        }
    } catch {
        Write-Log "Could not query CPU virtualization state: $_" 'WARN'
    }

    $features = @(
        'Microsoft-Windows-Subsystem-Linux',
        'VirtualMachinePlatform',
        'HypervisorPlatform',              # WHP API - lets VMware/VirtualBox coexist with Hyper-V
        'Microsoft-Hyper-V-All',           # not available on Home edition
        'Containers-DisposableClientVM'    # Windows Sandbox
    )
    foreach ($f in $features) {
        $feature = Get-WindowsOptionalFeature -Online -FeatureName $f -ErrorAction SilentlyContinue
        if (-not $feature) {
            Write-Log "Feature $f not available on this edition - skipping" 'WARN'
            continue
        }
        if ($feature.State -ne 'Enabled') {
            Write-Log "Enabling feature: $f"
            try {
                Enable-WindowsOptionalFeature -Online -FeatureName $f -All -NoRestart -ErrorAction Stop | Out-Null
                Write-Log "Feature enabled: $f (reboot required to activate)" 'OK'
            } catch {
                Write-Log "Failed to enable $f : $_" 'WARN'
            }
        } else {
            Write-Log "Feature already enabled: $f"
        }
    }

    # OpenSSH client - useful for everyone, low risk
    $sshClient = Get-WindowsCapability -Online -Name 'OpenSSH.Client~~~~0.0.1.0' -ErrorAction SilentlyContinue
    if ($sshClient -and $sshClient.State -ne 'Installed') {
        Write-Log 'Installing OpenSSH client'
        Add-WindowsCapability -Online -Name 'OpenSSH.Client~~~~0.0.1.0' | Out-Null
        Write-Log 'OpenSSH client installed' 'OK'
    }
}

# ---------------------------------------------------------------------------
# OpenSSH Server (inbound SSH for remote dev)
# ---------------------------------------------------------------------------
if (-not $SkipSSHServer) {
    Write-Log '--- OpenSSH server ---'
    try {
        $sshServer = Get-WindowsCapability -Online -Name 'OpenSSH.Server~~~~0.0.1.0' -ErrorAction SilentlyContinue
        if ($sshServer -and $sshServer.State -ne 'Installed') {
            Add-WindowsCapability -Online -Name 'OpenSSH.Server~~~~0.0.1.0' -ErrorAction Stop | Out-Null
            Write-Log 'OpenSSH server installed' 'OK'
        }
        if (Get-Service -Name sshd -ErrorAction SilentlyContinue) {
            Set-Service -Name sshd -StartupType Automatic -ErrorAction Stop
            if ((Get-Service sshd).Status -ne 'Running') {
                Start-Service -Name sshd -ErrorAction Stop
            }
            if (-not (Get-NetFirewallRule -Name 'OpenSSH-Server-In-TCP' -ErrorAction SilentlyContinue)) {
                New-NetFirewallRule -Name 'OpenSSH-Server-In-TCP' `
                    -DisplayName 'OpenSSH Server (sshd)' `
                    -Enabled True -Direction Inbound -Protocol TCP -Action Allow -LocalPort 22 | Out-Null
                Write-Log 'Firewall rule added for sshd (TCP/22)' 'OK'
            }
            Write-Log "sshd status: $((Get-Service sshd).Status)" 'OK'
        } else {
            Write-Log 'sshd service not present - skipping configuration' 'WARN'
        }
    } catch {
        Write-Log "OpenSSH server setup failed (not fatal): $($_.Exception.Message)" 'WARN'
    }
}

# ---------------------------------------------------------------------------
# Claude SSH access (opt-in via -AllowClaudeAccess)
# ---------------------------------------------------------------------------
if ($AllowClaudeAccess -and -not $SkipSSHServer) {
    Write-Log '--- Authorizing Claude SSH key ---'
    try {
        $sshDir   = 'C:\ProgramData\ssh'
        $keyFile  = Join-Path $sshDir 'administrators_authorized_keys'
        $claudeKey = 'ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIA5aJrAz4s48WOuXoflhKjT1vGxY3wlPiBDpNA85sSQO user@googleclidev'
        if (-not (Test-Path $sshDir)) {
            New-Item -ItemType Directory -Path $sshDir -Force | Out-Null
        }
        $existing = if (Test-Path $keyFile) { Get-Content $keyFile -Raw -ErrorAction SilentlyContinue } else { '' }
        if ($existing -notmatch [Regex]::Escape($claudeKey)) {
            Add-Content -Path $keyFile -Value $claudeKey -ErrorAction Stop
            Write-Log "Added Claude key to $keyFile" 'OK'
        } else {
            Write-Log 'Claude key already present'
        }
        # Windows OpenSSH refuses keys if file ACL is too permissive.
        icacls $keyFile /inheritance:r /grant 'Administrators:F' /grant 'SYSTEM:F' 2>&1 | Out-Null
        Write-Log 'ACL locked to Administrators + SYSTEM' 'OK'
    } catch {
        Write-Log "Claude SSH authorization failed: $($_.Exception.Message)" 'WARN'
    }
}

# ---------------------------------------------------------------------------
# Remote Desktop (NLA required - safer)
# ---------------------------------------------------------------------------
if (-not $SkipRDP) {
    Write-Log '--- Remote Desktop ---'
    Set-RegistryValue -Path 'HKLM:\SYSTEM\CurrentControlSet\Control\Terminal Server' `
                      -Name 'fDenyTSConnections' -Value 0
    Set-RegistryValue -Path 'HKLM:\SYSTEM\CurrentControlSet\Control\Terminal Server\WinStations\RDP-Tcp' `
                      -Name 'UserAuthentication' -Value 1
    Enable-NetFirewallRule -DisplayGroup 'Remote Desktop' -ErrorAction SilentlyContinue
    Write-Log 'RDP enabled (NLA required)' 'OK'
}

# ---------------------------------------------------------------------------
# Dev tools via winget (one-time; skipped in -Verify mode)
# ---------------------------------------------------------------------------
if (-not $SkipTools -and -not $Verify) {
    Write-Log '--- Dev tools (winget) ---'
    $winget = Get-Command winget -ErrorAction SilentlyContinue
    if (-not $winget) {
        Write-Log 'winget not found. Install "App Installer" from Microsoft Store, then re-run.' 'WARN'
    } else {
        $tools = @(
            'Git.Git',
            'Microsoft.VisualStudioCode',
            'Microsoft.WindowsTerminal',
            'Microsoft.PowerShell',
            'GitHub.cli',
            'Python.Python.3.12',
            'OpenJS.NodeJS.LTS',
            'Microsoft.PowerToys',
            '7zip.7zip',
            'Notepad++.Notepad++',
            'Tailscale.Tailscale'              # mesh VPN for WAN access to this box
        )
        if ($EnableKernelDevMode) {
            $tools += @(
                'Microsoft.WinDbg',                            # modern WinDbg (kernel debugger)
                'Microsoft.Sysinternals.ProcessExplorer',      # ProcExp
                'Microsoft.Sysinternals.ProcessMonitor',       # ProcMon
                'Microsoft.Sysinternals.Autoruns',             # Autoruns
                'Microsoft.Sysinternals.DebugView',            # DebugView
                'WinSiderSS.SystemInformer',                   # advanced ProcExp-style tool
                'WiresharkFoundation.Wireshark'                # packet capture
            )
        }
        foreach ($id in $tools) {
            Write-Log "winget install $id"
            & winget install --exact --id $id --silent `
                --accept-package-agreements --accept-source-agreements `
                --disable-interactivity --no-upgrade 2>&1 | Out-Null
            switch ($LASTEXITCODE) {
                0           { Write-Log "Installed: $id" 'OK' }
                -1978335189 { Write-Log "Already up-to-date: $id" }     # APPINSTALLER_CLI_ERROR_UPDATE_NOT_APPLICABLE
                -1978335212 { Write-Log "Package not found: $id" 'WARN' } # NO_APPLICABLE_INSTALLER
                default     { Write-Log "winget exit $LASTEXITCODE for $id (continuing)" 'WARN' }
            }
        }
    }
}

# ---------------------------------------------------------------------------
# Windows Defender folder exclusions (dev source roots only)
# ---------------------------------------------------------------------------
if (-not $SkipDefenderExclusions) {
    Write-Log '--- Defender dev-folder exclusions ---'
    try {
        $mpStatus = Get-MpComputerStatus -ErrorAction Stop
        if ($mpStatus.IsTamperProtected) {
            Write-Log 'Defender Tamper Protection is ON - exclusions will be rejected.' 'WARN'
            Write-Log 'Disable it in Settings > Privacy & security > Virus & threat protection >' 'WARN'
            Write-Log '  Manage settings > Tamper Protection, then re-run this script.' 'WARN'
        }
    } catch {
        Write-Log "Defender status query failed: $_" 'WARN'
    }
    $excludes = @(
        "$env:USERPROFILE\source",
        "$env:USERPROFILE\repos",
        "$env:USERPROFILE\dev",
        "$env:USERPROFILE\.cargo",
        "$env:USERPROFILE\go",
        "$env:USERPROFILE\.gradle",
        "$env:USERPROFILE\.m2",
        "$env:USERPROFILE\AppData\Local\pnpm",
        "$env:USERPROFILE\AppData\Local\npm-cache"
    )
    foreach ($p in $excludes) {
        if (-not (Test-Path $p)) { New-Item -ItemType Directory -Path $p -Force | Out-Null }
        try {
            Add-MpPreference -ExclusionPath $p -ErrorAction Stop
            Write-Log "Defender exclusion added: $p" 'OK'
        } catch {
            Write-Log "Defender exclusion exists or unavailable: $p"
        }
    }
}

# ---------------------------------------------------------------------------
# Power: no sleep / hibernate on AC
# ---------------------------------------------------------------------------
Write-Log '--- Power profile (AC) ---'
powercfg /change standby-timeout-ac   0
powercfg /change hibernate-timeout-ac 0
powercfg /change monitor-timeout-ac  15
Write-Log 'AC: no standby, no hibernate, monitor 15 min' 'OK'

# ---------------------------------------------------------------------------
# Kernel-mode dev / DMA testing  (opt-in; reduces security)
# ---------------------------------------------------------------------------
if ($EnableKernelDevMode) {
    Write-Log '--- Kernel dev mode (DMA/driver testing) ---' 'WARN'
    Write-Log 'This disables VBS/HVCI/Credential Guard and enables test signing.' 'WARN'
    Write-Log 'You will see a "Test Mode" watermark on the desktop - that is expected.' 'WARN'

    # Suspend BitLocker for one reboot so bcdedit/BCD changes do not trigger
    # a recovery-key prompt on next boot.
    try {
        $bl = Get-BitLockerVolume -MountPoint $env:SystemDrive -ErrorAction Stop
        if ($bl.ProtectionStatus -eq 'On') {
            Write-Log 'Suspending BitLocker on system drive for 1 reboot' 'WARN'
            Suspend-BitLocker -MountPoint $env:SystemDrive -RebootCount 1 | Out-Null
        }
    } catch {
        Write-Log "BitLocker not in use or unavailable: $_"
    }

    # ----- Secure Boot check (testsigning is blocked when Secure Boot is on)
    $secureBoot = $false
    try { $secureBoot = (Confirm-SecureBootUEFI -ErrorAction Stop) } catch { }
    if ($secureBoot) {
        Write-Log 'Secure Boot is ENABLED.' 'WARN'
        Write-Log 'bcdedit /set testsigning on will FAIL until Secure Boot is disabled' 'WARN'
        Write-Log 'in BIOS/UEFI firmware. Reboot, enter setup, disable Secure Boot, retry.' 'WARN'
    }

    # ----- BCD: test signing + kernel debugger ----------------------------
    Write-Log 'bcdedit: test signing on, kernel debug on (local KD)'
    & bcdedit.exe /set testsigning on            2>&1 | Out-Null
    if ($LASTEXITCODE -ne 0) {
        Write-Log "bcdedit /set testsigning on FAILED (exit $LASTEXITCODE). Likely Secure Boot." 'WARN'
    } else {
        Write-Log 'bcdedit: testsigning on' 'OK'
    }
    & bcdedit.exe /debug on                      2>&1 | Out-Null
    if ($LASTEXITCODE -ne 0) { Write-Log "bcdedit /debug on FAILED (exit $LASTEXITCODE)" 'WARN' }
    & bcdedit.exe /dbgsettings LOCAL             2>&1 | Out-Null
    if ($LASTEXITCODE -ne 0) { Write-Log "bcdedit /dbgsettings LOCAL FAILED (exit $LASTEXITCODE)" 'WARN' }

    # ----- VBS / HVCI / Memory Integrity OFF ------------------------------
    Write-Log 'Disabling VBS / HVCI / Memory Integrity'
    Set-RegistryValue -Path 'HKLM:\SYSTEM\CurrentControlSet\Control\DeviceGuard' `
                      -Name 'EnableVirtualizationBasedSecurity' -Value 0
    Set-RegistryValue -Path 'HKLM:\SYSTEM\CurrentControlSet\Control\DeviceGuard' `
                      -Name 'RequirePlatformSecurityFeatures'   -Value 0
    Set-RegistryValue -Path 'HKLM:\SYSTEM\CurrentControlSet\Control\DeviceGuard' `
                      -Name 'HypervisorEnforcedCodeIntegrity'   -Value 0
    Set-RegistryValue -Path 'HKLM:\SYSTEM\CurrentControlSet\Control\DeviceGuard\Scenarios\HypervisorEnforcedCodeIntegrity' `
                      -Name 'Enabled'   -Value 0
    Set-RegistryValue -Path 'HKLM:\SYSTEM\CurrentControlSet\Control\DeviceGuard\Scenarios\HypervisorEnforcedCodeIntegrity' `
                      -Name 'WasEnabledBy' -Value 0

    # ----- Credential Guard OFF -------------------------------------------
    Set-RegistryValue -Path 'HKLM:\SYSTEM\CurrentControlSet\Control\Lsa' `
                      -Name 'LsaCfgFlags' -Value 0

    # ----- Driver signature enforcement: testsigning is the supported knob
    # (nointegritychecks is deprecated/blocked when Secure Boot is on, so we
    # do not set it - testsigning + a self-signed cert is the modern path.)

    # ----- Optional: hypervisor off (full DMA / IOMMU-free) ---------------
    if ($DisableHypervisor) {
        Write-Log 'Disabling hypervisor (hypervisorlaunchtype=off)' 'WARN'
        Write-Log 'This BREAKS WSL2, Hyper-V VMs, Windows Sandbox, Credential Guard.' 'WARN'
        & bcdedit.exe /set hypervisorlaunchtype off 2>&1 | Out-Null
        if ($LASTEXITCODE -ne 0) {
            Write-Log "bcdedit hypervisorlaunchtype off FAILED (exit $LASTEXITCODE)" 'WARN'
        } else {
            Write-Log 'Hypervisor disabled (effective after reboot)' 'OK'
        }
    }

    Write-Log 'Kernel dev mode configured. Reboot required.' 'OK'
    Write-Log 'NOTE: Kernel DMA Protection (Thunderbolt) is a BIOS/UEFI setting and' 'WARN'
    Write-Log '      cannot be toggled from Windows. Configure it in firmware setup.' 'WARN'
}

# ---------------------------------------------------------------------------
# PowerShell profile (only created if absent)
# ---------------------------------------------------------------------------
if (-not $Verify) {
    Write-Log '--- PowerShell profile ---'
    $profilePath = $PROFILE.CurrentUserAllHosts
    $profileDir  = Split-Path $profilePath -Parent
    if (-not (Test-Path $profileDir)) { New-Item -ItemType Directory -Path $profileDir -Force | Out-Null }
    if (-not (Test-Path $profilePath)) {
        @"
# Auto-generated by Setup-DevWorkstation.ps1
Set-PSReadLineOption -PredictionSource HistoryAndPlugin -EditMode Windows
Set-PSReadLineKeyHandler -Key Tab -Function MenuComplete
function gst { git status }
function gco { git checkout @args }
function gp  { git pull --rebase }
function gl  { git log --oneline --graph --decorate -20 }
"@ | Set-Content -Path $profilePath -Encoding UTF8
        Write-Log "Created profile: $profilePath" 'OK'
    } else {
        Write-Log "Profile already exists: $profilePath"
    }
}

# ---------------------------------------------------------------------------
# Startup scheduled task: re-apply settings if anything reverts them
# ---------------------------------------------------------------------------
if (-not $SkipScheduledTask -and -not $Verify) {
    Write-Log '--- Startup re-apply task ---'
    $taskName   = 'DevWorkstation-Reapply'
    $scriptDest = Join-Path $logDir 'Setup-DevWorkstation.ps1'
    Copy-Item -Path $PSCommandPath -Destination $scriptDest -Force

    $action = New-ScheduledTaskAction -Execute 'powershell.exe' -Argument (
        "-NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden " +
        "-File `"$scriptDest`" -Verify -SkipTools -SkipScheduledTask"
    )
    $trigger   = New-ScheduledTaskTrigger -AtStartup
    $principal = New-ScheduledTaskPrincipal -UserId 'SYSTEM' `
                    -LogonType ServiceAccount -RunLevel Highest
    $settings  = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries `
                                              -DontStopIfGoingOnBatteries `
                                              -StartWhenAvailable

    Register-ScheduledTask -TaskName $taskName -Action $action -Trigger $trigger `
        -Principal $principal -Settings $settings -Force | Out-Null
    Write-Log "Scheduled task registered: $taskName (runs at startup as SYSTEM)" 'OK'
}

Write-Log '=== Setup-DevWorkstation complete ===' 'OK'
Write-Log "Log: $logFile"

if (-not $Verify) {
    Write-Host ''
    Write-Host 'No automatic restart was performed.' -ForegroundColor Green
    Write-Host 'A manual reboot is required for the following to take effect:' -ForegroundColor Green
    Write-Host ''
    Write-Host 'Next steps:' -ForegroundColor Green
    Write-Host '  1. REBOOT (at your convenience) - required to activate WSL / Hyper-V / VM Platform'
    if ($EnableKernelDevMode) {
        Write-Host '     and to apply test signing / VBS-off / debug settings.' -ForegroundColor Yellow
    }
    $wslLine = '  2. After reboot, run:  wsl --install -d Ubuntu'
    if ($DisableHypervisor) { $wslLine += '   # SKIP: hypervisor is off, WSL2 will not start' }
    Write-Host $wslLine
    Write-Host '  3. Authenticate Tailscale (interactive, opens browser):'
    Write-Host '       tailscale up'
    Write-Host '     Then SSH/RDP/WinDbg-net work from anywhere via the tailnet IP.'
    Write-Host '  4. Re-run this script anytime - it is idempotent.'
    Write-Host "  5. Logs:  $logFile"
    if ($EnableKernelDevMode) {
        Write-Host ''
        Write-Host 'Kernel dev mode notes:' -ForegroundColor Yellow
        Write-Host '  - Verify with:  bcdedit /enum {current}    (look for testsigning Yes)'
        Write-Host '  - Verify VBS off:  msinfo32  -> Device Security -> Virtualization-based security: Not enabled'
        Write-Host '  - For network kernel debug:  bcdedit /dbgsettings net hostip:<IP> port:50000 key:<key>'
        Write-Host '  - Sign your own driver dev cert:  New-SelfSignedCertificate -Type CodeSigningCert ...'
        Write-Host '  - DMA Protection / IOMMU policy is in BIOS - not scriptable from Windows.'
    }
}
