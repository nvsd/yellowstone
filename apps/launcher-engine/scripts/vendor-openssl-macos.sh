#!/bin/sh
# Copies OpenSSL's headers and static libcrypto into native/vendor/openssl so
# the engine links it into the program on macOS. Needs OpenSSL 3.5 or newer
# (ML-DSA-65 and X25519MLKEM768). Usage: vendor-openssl-macos.sh [prefix]
set -eu
here=$(cd "$(dirname "$0")/.." && pwd)
if [ $# -ge 1 ]; then
  prefix=$1
elif brew --prefix --installed openssl@3 >/dev/null 2>&1; then
  prefix=$(brew --prefix --installed openssl@3)
else
  prefix=$(brew --prefix --installed openssl)
fi
ver=$("$prefix/bin/openssl" version | awk '{print $2}')
major=$(echo "$ver" | cut -d. -f1)
minor=$(echo "$ver" | cut -d. -f2)
if [ "$major" -lt 3 ] || { [ "$major" -eq 3 ] && [ "$minor" -lt 5 ]; }; then
  echo "OpenSSL $ver at $prefix is older than 3.5" >&2
  exit 1
fi
[ -f "$prefix/lib/libcrypto.a" ] || { echo "no libcrypto.a under $prefix/lib" >&2; exit 1; }
dest="$here/native/vendor/openssl"
rm -rf "$dest/include/openssl"
mkdir -p "$dest/include" "$dest/lib"
cp -R "$prefix/include/openssl" "$dest/include/openssl"
cp "$prefix/lib/libcrypto.a" "$dest/lib/libcrypto.a"
echo "OpenSSL $ver from $prefix"
echo "libcrypto.a  sha256 $(shasum -a 256 "$dest/lib/libcrypto.a" | awk '{print $1}')"
