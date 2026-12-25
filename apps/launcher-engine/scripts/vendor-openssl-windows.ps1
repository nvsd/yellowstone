# Copies OpenSSL headers and the static libcrypto library into
# native/vendor/openssl so the Windows build links real crypto.
#
#   pwsh scripts/vendor-openssl-windows.ps1 [-OpenSslRoot "C:\Program Files\OpenSSL"]
#
# Requires OpenSSL 3.5 or newer (ML-DSA-65 and X25519MLKEM768). libcrypto is
# linked statically, so nothing extra is needed at run time. -Crt picks the
# library built for the static (MT) or dynamic (MD) C runtime.
# Prints the version and SHA-256 of what was used so a build can be traced.
param(
    [string]$OpenSslRoot = "C:\Program Files\OpenSSL",
    [string]$MinVersion = "3.5.0",
    [ValidateSet("MT", "MD")][string]$Crt = "MT"
)
$ErrorActionPreference = "Stop"
$exe = Join-Path $OpenSslRoot "bin\openssl.exe"
if (-not (Test-Path $exe)) { throw "openssl.exe not found under $OpenSslRoot" }
$text = & $exe version
if ($text -notmatch "OpenSSL (\d+\.\d+\.\d+)") { throw "cannot read OpenSSL version from: $text" }
$found = [version]$Matches[1]
if ($found -lt [version]$MinVersion) { throw "OpenSSL $found is too old; need $MinVersion or newer" }

$include = Join-Path $OpenSslRoot "include\openssl"
$lib = Join-Path $OpenSslRoot "lib\VC\x64\$Crt\libcrypto_static.lib"
if (-not (Test-Path (Join-Path $include "evp.h"))) { throw "OpenSSL headers not found under $OpenSslRoot\include" }
if (-not (Test-Path $lib)) { throw "libcrypto_static.lib not found at $lib" }

$dest = Join-Path $PSScriptRoot "..\native\vendor\openssl"
$destInclude = Join-Path $dest "include\openssl"
if (Test-Path $destInclude) { Remove-Item $destInclude -Recurse -Force }
Copy-Item $include $destInclude -Recurse
Copy-Item $lib (Join-Path $dest "lib\libcrypto_static.lib") -Force

Write-Host "OpenSSL $found from $OpenSslRoot ($Crt runtime)"
Write-Host ("libcrypto_static.lib  sha256 " + (Get-FileHash $lib -Algorithm SHA256).Hash.ToLower())
