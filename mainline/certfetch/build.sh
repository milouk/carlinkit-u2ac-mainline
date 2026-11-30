#!/bin/sh
# SPDX-License-Identifier: GPL-3.0-or-later
# mainline/certfetch/build.sh [EXTRA_CFLAGS...] -> out/u2ac-certfetch: static armv7 musl (cortex-a7, Thumb-2),
# stripped, ~200 KB. The dongle's car-side certificate refresh (u2ac-home cert step) runs it.
# mbedTLS 3.6.2 fetched once into dl/ and checked against its release sha256, unpacked into src/, built with
# config/u2ac_mbedtls_config.h (TLS 1.2 client, ECDHE + AES-GCM/ChaCha20, X.509, no PSA/TLS 1.3/debug).
# gen_roots.sh turns roots/ into roots.h and refuses a root whose sha256 differs from pins.txt.
# zig cc from the u2ac-aa-build image (python3 -m ziglang), as for aa-proxy-rs (mainline/aa-build).
# dl/, src/, out/ and roots.h are build products (.gitignore).
set -eu
D=$(cd "$(dirname "$0")" && pwd)
V=3.6.2
URL=https://github.com/Mbed-TLS/mbedtls/releases/download/mbedtls-$V/mbedtls-$V.tar.bz2
SHA=8b54fb9bcf4d5a7078028e0520acddefb7900b3e66fec7f7175bb5b7d85ccdca
mkdir -p "$D/dl" "$D/src" "$D/out"
T=$D/dl/mbedtls-$V.tar.bz2
if [ ! -s "$T" ]; then curl -fsSL -o "$T.part" "$URL"; mv "$T.part" "$T"; fi
got=$(shasum -a 256 "$T" | cut -c1-64)
[ "$got" = "$SHA" ] || { echo "certfetch: $T has sha256 $got, want $SHA" >&2; rm -f "$T"; exit 1; }
[ -d "$D/src/mbedtls-$V/library" ] || tar -xjf "$T" -C "$D/src"
sh "$D/gen_roots.sh"
docker build -q -t u2ac-aa-build "$D/../aa-build" > /dev/null
docker run --rm -v "$D:/w" -w /w -e EXTRA="$*" -e V="$V" u2ac-aa-build sh -c '
  set -e
  M=src/mbedtls-$V
  python3 -m ziglang cc -target arm-linux-musleabihf -mcpu=cortex_a7 -mthumb -Os -fno-sanitize=all \
    -ffunction-sections -fdata-sections -fno-unwind-tables -fno-asynchronous-unwind-tables \
    "-DMBEDTLS_CONFIG_FILE=\"u2ac_mbedtls_config.h\"" -Iconfig -I$M/include -I$M/library $EXTRA \
    -static -Wl,--gc-sections -s -o out/u2ac-certfetch u2ac-certfetch.c $M/library/*.c
'
ls -l "$D/out/u2ac-certfetch"
file "$D/out/u2ac-certfetch" 2> /dev/null || true
