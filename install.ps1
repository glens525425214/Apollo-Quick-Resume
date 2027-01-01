# Installer for Apollo-Quick-Resume
# Automatically configures "Steam Big Picture" in Apollo / Sunshine apps.json.
# Run in PowerShell as Administrator!

param(
    [string]$AppName = "Steam Big Picture",
    [string]$AppsPath = ""
)

$ErrorActionPreference = "Stop"

# Self-elevate if not running as Administrator
if (-not ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
    $argList = "-ExecutionPolicy Bypass -NoProfile -File `"$PSCommandPath`" -AppName `"$AppName`""
    if ($AppsPath) { $argList += " -AppsPath `"$AppsPath`"" }
    Start-Process powershell -Verb runAs -ArgumentList $argList
    exit
}

# Auto-detect Apollo or Sunshine apps.json
if (-not $AppsPath) {
    $candidates = @(
        "C:\Program Files\Apollo\config\apps.json",
        "C:\Program Files\Sunshine\config\apps.json"
    )
    foreach ($c in $candidates) {
        if (Test-Path $c) { $AppsPath = $c; break }
    }
}

if (-not $AppsPath -or -not (Test-Path $AppsPath)) {
    throw "Could not find Apollo/Sunshine apps.json. Pass it manually with -AppsPath 'C:\path\to\apps.json'."
}

$backupPath = "$AppsPath.bak"
if (-not (Test-Path $backupPath)) {
    Copy-Item -Path $AppsPath -Destination $backupPath -Force
    Write-Host "Backup saved: $backupPath"
}

$resumeScript  = Join-Path $PSScriptRoot "resume_game.ps1"
$suspendScript = Join-Path $PSScriptRoot "suspend_game.ps1"

if (-not (Test-Path $resumeScript) -or -not (Test-Path $suspendScript)) {
    throw "Missing resume_game.ps1 or suspend_game.ps1 in $PSScriptRoot"
}

$cfg = Get-Content -Path $AppsPath -Raw -Encoding UTF8 | ConvertFrom-Json
$target = $cfg.apps | Where-Object { $_.name -eq $AppName } | Select-Object -First 1
if (-not $target) {
    throw "App '$AppName' not found in $AppsPath. Pass another name with -AppName '...'."
}

$target.'terminate-on-pause' = $false

$stateCmd = @(
    [PSCustomObject]@{
        do       = "powershell -WindowStyle Hidden -ExecutionPolicy Bypass -File `"$resumeScript`""
        elevated = $false
        undo     = "powershell -WindowStyle Hidden -ExecutionPolicy Bypass -File `"$suspendScript`""
    }
)
$target | Add-Member -NotePropertyName 'state-cmd' -NotePropertyValue $stateCmd -Force

$json = $cfg | ConvertTo-Json -Depth 10
$utf8NoBom = New-Object System.Text.UTF8Encoding($false)
[System.IO.File]::WriteAllText($AppsPath, $json, $utf8NoBom)
Write-Host "Updated '$AppName' in: $AppsPath"

$svc = Get-Service | Where-Object { $_.DisplayName -match "Apollo|Sunshine" -or $_.Name -match "Apollo|Sunshine" } | Select-Object -First 1
if ($svc) {
    Restart-Service -Name $svc.Name -Force
    Write-Host "Restarted service: $($svc.DisplayName) ($($svc.Name))"
} else {
    Write-Host "Please restart Apollo/Sunshine manually."
}

Write-Host "`nDONE! Apollo-Quick-Resume is now active for '$AppName'."
