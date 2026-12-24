<#
.SYNOPSIS
    Builds and configures Geyser Native Steam Streaming Host on Windows 10/11 (x86-64).

.DESCRIPTION
    Compiles `geyser-host.exe` using the Blood compiler (https://blood-lang.org) with native
    Win32 DXGI Desktop Duplication, Media Foundation Hardware H.264/HEVC MFT (NVENC/AMF/QuickSync),
    WASAPI Loopback, SendInput, ViGEmBus Xbox 360 virtual gamepad, and Display Mode Matching.
    Optionally adds Windows Defender Firewall rules for LAN streaming ports 47984-47987.

.EXAMPLE
    pwsh -File scripts/build-windows.ps1 -AddFirewallRules
#>
param(
    [switch]$AddFirewallRules,
    [switch]$InstallStartupTask,
    [string]$Pin = ""
)

$ErrorActionPreference = "Stop"
$Root = Resolve-Path (Join-Path $PSScriptRoot "..")

if (-not (Get-Command blood -ErrorAction SilentlyContinue)) {
    Write-Host "Blood compiler not found on PATH." -ForegroundColor Yellow
    Write-Host "Install Blood for Windows from https://blood-lang.org (requires PowerShell 7, Clang 16+, MSVC Build Tools, Windows SDK)."
    exit 1
}

Push-Location $Root
try {
    Write-Host "==> Checking & testing Blood core..." -ForegroundColor Cyan
    blood check
    blood test geyser_core

    New-Item -ItemType Directory -Force -Path "dist\windows" | Out-Null
    Write-Host "==> Building native Windows geyser-host.exe (DXGI + Media Foundation + WASAPI + ViGEm)..." -ForegroundColor Cyan
    blood build geyser_host.main --release -o "dist\windows\geyser-host.exe"
} finally {
    Pop-Location
}

$ExePath = Join-Path $Root "dist\windows\geyser-host.exe"
Write-Host "==> Built: $ExePath" -ForegroundColor Green

# Check ViGEmBus virtual controller driver presence
$Vigem = Get-PnpDevice -FriendlyName "*ViGEm*" -ErrorAction SilentlyContinue
if (-not $Vigem) {
    Write-Host "[Info] ViGEmBus driver not detected. Keyboard & mouse work immediately;" -ForegroundColor Yellow
    Write-Host "       install ViGEmBus (https://github.com/nefarius/ViGEmBus/releases) for virtual Xbox 360 gamepad support."
} else {
    Write-Host "[OK] ViGEmBus virtual gamepad driver detected." -ForegroundColor Green
}

if ($AddFirewallRules) {
    Write-Host "==> Adding Windows Firewall LAN rules for Geyser (TCP 47984, UDP 47985-47987)..." -ForegroundColor Cyan
    New-NetFirewallRule -DisplayName "Geyser Steam Host (TCP Control)" -Direction Inbound -Protocol TCP -LocalPort 47984 -Action Allow -Profile Private -ErrorAction SilentlyContinue | Out-Null
    New-NetFirewallRule -DisplayName "Geyser Steam Host (UDP Media/Input/Discovery)" -Direction Inbound -Protocol UDP -LocalPort 47985-47987 -Action Allow -Profile Private -ErrorAction SilentlyContinue | Out-Null
    Write-Host "[OK] Firewall rules configured on Private LAN profile." -ForegroundColor Green
}

if ($InstallStartupTask) {
    $Args = if ($Pin) { "--pin $Pin" } else { "" }
    $Action = New-ScheduledTaskAction -Execute $ExePath -Argument $Args
    $Trigger = New-ScheduledTaskTrigger -AtLogOn
    Register-ScheduledTask -TaskName "GeyserSteamHost" -Action $Action -Trigger $Trigger -RunLevel Highest -Force | Out-Null
    Write-Host "[OK] Installed logon scheduled task 'GeyserSteamHost'." -ForegroundColor Green
}

Write-Host ""
Write-Host "Start your Windows gaming PC host with:" -ForegroundColor Cyan
Write-Host "  .\dist\windows\geyser-host.exe" -ForegroundColor White
Write-Host "Then open Geyser.app on your Mac and enter the 6-digit PIN shown once."
