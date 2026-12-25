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

# Import MSVC / Windows SDK environment if not already running inside a VS Developer Prompt
if (-not $env:LIB -or -not $env:INCLUDE) {
    $VcVars = ""
    $VsWhere = "${env:ProgramFiles(x86)}\Microsoft Visual Studio\Installer\vswhere.exe"
    if (Test-Path $VsWhere) {
        $VsPath = & $VsWhere -latest -products * -requires Microsoft.VisualStudio.Component.VC.Tools.x86.x64 -property installationPath 2>$null
        if ($VsPath) {
            $Cand = Join-Path $VsPath "VC\Auxiliary\Build\vcvars64.bat"
            if (Test-Path $Cand) { $VcVars = $Cand }
        }
    }
    if (-not $VcVars) {
        $FallbackPaths = @(
            "C:\Program Files (x86)\Microsoft Visual Studio\2022\BuildTools\VC\Auxiliary\Build\vcvars64.bat",
            "C:\Program Files\Microsoft Visual Studio\2022\BuildTools\VC\Auxiliary\Build\vcvars64.bat",
            "C:\Program Files\Microsoft Visual Studio\2022\Community\VC\Auxiliary\Build\vcvars64.bat",
            "C:\Program Files\Microsoft Visual Studio\2022\Professional\VC\Auxiliary\Build\vcvars64.bat",
            "C:\Program Files\Microsoft Visual Studio\2022\Enterprise\VC\Auxiliary\Build\vcvars64.bat"
        )
        foreach ($p in $FallbackPaths) {
            if (Test-Path $p) { $VcVars = $p; break }
        }
    }
    if ($VcVars) {
        Write-Host "==> Importing MSVC / Windows SDK environment from $VcVars..." -ForegroundColor Cyan
        cmd /c "`"$VcVars`" >nul && set" | ForEach-Object {
            if ($_ -match '^([^=]+)=(.*)$') {
                Set-Item -Path "Env:$($matches[1])" -Value $matches[2]
            }
        }
    }
}

Push-Location $Root
try {
    Write-Host "==> Checking & testing Blood core + host encoder..." -ForegroundColor Cyan
    blood check
    if ($LASTEXITCODE -ne 0) { throw "blood check failed with exit code $LASTEXITCODE" }
    blood test -k geyser_core
    if ($LASTEXITCODE -ne 0) { throw "blood test geyser_core failed with exit code $LASTEXITCODE" }
    blood test -k geyser_host
    if ($LASTEXITCODE -ne 0) { throw "blood test geyser_host failed with exit code $LASTEXITCODE" }

    New-Item -ItemType Directory -Force -Path "dist\windows" | Out-Null
    Write-Host "==> Building native Windows geyser-host.exe (DXGI + Media Foundation + WASAPI + ViGEm)..." -ForegroundColor Cyan
    blood build geyser_host.main --release -o "dist\windows\geyser-host.exe"
    if ($LASTEXITCODE -ne 0) { throw "blood build failed with exit code $LASTEXITCODE" }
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

# Check optional Windows Virtual Display Driver (for edge-to-edge 16:10 MacBook fullscreen)
$Vdd = Get-PnpDevice -Class Display -ErrorAction SilentlyContinue | Where-Object { $_.FriendlyName -match "Virtual Display|MttVDD|SudoVDA|IddSample" }
if (-not $Vdd) {
    Write-Host "[Tip] Want edge-to-edge 16:10 MacBook fullscreen (zero black bars) without changing your physical monitor?" -ForegroundColor Cyan
    Write-Host "      Install Virtual Display Driver: winget install MikeTheTech.VirtualDisplayDriver" -ForegroundColor White
    Write-Host "      Geyser automatically detects and targets it!" -ForegroundColor Gray
} else {
    Write-Host "[OK] Virtual Display Driver detected — Geyser will auto-match your Mac's 16:10 resolution & 120Hz!" -ForegroundColor Green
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
