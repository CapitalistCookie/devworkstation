<#
.SYNOPSIS
    Bootstrap: download Setup-DevWorkstation.ps1 from GitHub and run it.

.DESCRIPTION
    Run this in an ELEVATED PowerShell window. It downloads the main script
    from a GitHub raw URL, saves it to %ProgramData%\DevWorkstation\, then
    invokes it. The main script handles all dev-workstation provisioning.

    No restart is triggered by either this bootstrap or the main script.

.PARAMETER Repo
    GitHub repo in "owner/repo" form. Defaults to the env var GITHUB_REPO
    or CapitalistCookie/devworkstation. Override at runtime.

.PARAMETER Branch
    Branch / tag / commit SHA to pull from. Default: main.

.PARAMETER MainArgs
    Arguments to forward to Setup-DevWorkstation.ps1, as an array of strings.
    Default: -EnableKernelDevMode (DMA + virtualization).

.EXAMPLE
    # One-liner from elevated PowerShell (default: DMA + virtualization):
    iex (iwr -UseBasicParsing 'https://raw.githubusercontent.com/CapitalistCookie/devworkstation/main/Install-DevWorkstation.ps1').Content

.EXAMPLE
    # Pin to a specific commit SHA for reproducibility:
    $env:GITHUB_BRANCH = 'a1b2c3d4'
    iex (iwr -UseBasicParsing 'https://raw.githubusercontent.com/CapitalistCookie/devworkstation/main/Install-DevWorkstation.ps1').Content

.EXAMPLE
    # Run with custom args:
    $env:DEV_ARGS = '-EnableKernelDevMode -DisableHypervisor'
    iex (iwr -UseBasicParsing 'https://raw.githubusercontent.com/CapitalistCookie/devworkstation/main/Install-DevWorkstation.ps1').Content
#>

[CmdletBinding()]
param(
    [string]$Repo   = $(if ($env:GITHUB_REPO)   { $env:GITHUB_REPO }   else { 'CapitalistCookie/devworkstation' }),
    [string]$Branch = $(if ($env:GITHUB_BRANCH) { $env:GITHUB_BRANCH } else { 'main' }),
    [string[]]$MainArgs = @('-EnableKernelDevMode')
)

$ErrorActionPreference = 'Stop'
$ProgressPreference    = 'SilentlyContinue'   # speeds up Invoke-WebRequest

# Bypass execution policy in THIS process so we can invoke the downloaded
# .ps1 file. Process scope only - does not persist beyond this session.
try {
    Set-ExecutionPolicy -Scope Process -ExecutionPolicy Bypass -Force
} catch {
    Write-Host "[bootstrap] WARN: could not set process exec policy: $_" -ForegroundColor Yellow
}

# Allow override via DEV_ARGS env var (works under iex without param binding)
if ($env:DEV_ARGS) {
    $MainArgs = $env:DEV_ARGS.Split(' ', [StringSplitOptions]::RemoveEmptyEntries)
}

$url    = "https://raw.githubusercontent.com/$Repo/$Branch/Setup-DevWorkstation.ps1"
$dstDir = Join-Path $env:ProgramData 'DevWorkstation'
$dst    = Join-Path $dstDir 'Setup-DevWorkstation.ps1'

if (-not (Test-Path $dstDir)) {
    New-Item -ItemType Directory -Path $dstDir -Force | Out-Null
}

Write-Host "[bootstrap] Repo:     $Repo @ $Branch"
Write-Host "[bootstrap] URL:      $url"
Write-Host "[bootstrap] Dest:     $dst"
Write-Host "[bootstrap] Args:     $($MainArgs -join ' ')"
Write-Host ''

try {
    Invoke-WebRequest -Uri $url -OutFile $dst -UseBasicParsing
} catch {
    Write-Host "[bootstrap] ERROR: download failed: $_" -ForegroundColor Red
    Write-Host "[bootstrap] Check that $Repo/$Branch contains Setup-DevWorkstation.ps1" -ForegroundColor Red
    exit 1
}

# Unblock the downloaded file (Mark-of-the-Web)
Unblock-File -Path $dst -ErrorAction SilentlyContinue

Write-Host "[bootstrap] Invoking main script..." -ForegroundColor Cyan
& $dst @MainArgs
$exit = $LASTEXITCODE
Write-Host "[bootstrap] Main script exited with code $exit"
exit $exit
