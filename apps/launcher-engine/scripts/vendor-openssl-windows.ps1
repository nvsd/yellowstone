# Copies OpenSSL headers and the libcrypto import library into
# native/vendor/openssl so the Windows build links real crypto.
#
#   pwsh scripts/vendor-openssl-windows.ps1 [-OpenSslRoot "C:\Program Files\OpenSSL"]
#
# Requires OpenSSL 3.5 or newer (ML-DSA-65 and X25519MLKEM768). The matching
# libcrypto-3-x64.dll must be on PATH, or beside the launcher, at run time.
# Prints the version and SHA-256 of what was used so a build can be traced.
param(
    [string]$OpenSslRoot = "C:\Program Files\OpenSSL",
    [string]$MinVersion = "3.5.0"
)
$ErrorActionPreference = "Stop"
$exe = Join-Path $OpenSslRoot "bin\openssl.exe"
if (-not (Test-Path $exe)) { throw "openssl.exe not found under $OpenSslRoot" }
$text = & $exe version
if ($text -notmatch "OpenSSL (\d+\.\d+\.\d+)") { throw "cannot read OpenSSL version from: $text" }
$found = [version]$Matches[1]
if ($found -lt [version]$MinVersion) { throw "OpenSSL $found is too old; need $MinVersion or newer" }

$include = Join-Path $OpenSslRoot "include\openssl"
$lib = @("lib\VC\x64\MD\libcrypto.lib", "lib\libcrypto.lib") | ForEach-Object { Join-Path $OpenSslRoot $_ } | Where-Object { Test-Path $_ } | Select-Object -First 1
$dll = Get-ChildItem (Join-Path $OpenSslRoot "bin") -Filter "libcrypto-3*.dll" | Select-Object -First 1
if (-not (Test-Path (Join-Path $include "evp.h"))) { throw "OpenSSL headers not found under $OpenSslRoot\include" }
if (-not $lib) { throw "libcrypto.lib not found under $OpenSslRoot\lib" }
if (-not $dll) { throw "libcrypto-3*.dll not found under $OpenSslRoot\bin" }

$dest = Join-Path $PSScriptRoot "..\native\vendor\openssl"
$destInclude = Join-Path $dest "include\openssl"
if (Test-Path $destInclude) { Remove-Item $destInclude -Recurse -Force }
Copy-Item $include $destInclude -Recurse
Copy-Item $lib (Join-Path $dest "lib\libcrypto.lib") -Force

Write-Host "OpenSSL $found from $OpenSslRoot"
Write-Host ("libcrypto.lib  sha256 " + (Get-FileHash $lib -Algorithm SHA256).Hash.ToLower())
Write-Host ("$($dll.Name)  sha256 " + (Get-FileHash $dll.FullName -Algorithm SHA256).Hash.ToLower())
Write-Host "Run time needs $($dll.FullName) on PATH or beside the launcher."
