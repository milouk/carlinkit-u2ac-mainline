#!/bin/sh
# SPDX-License-Identifier: GPL-3.0-or-later
# mainline/wg/build.sh -> out/wg: WireGuard's own configuration tool (wireguard-tools, GPL-2.0), static armv7 musl
# (cortex-a7, Thumb-2), stripped. The dongle's WireGuard peer for the drive-log upload (u2ac-home phone) sets its
# keys and peer with `wg setconf` on the kernel's wireguard module.
# The release snapshot is fetched once into dl/ and checked against its sha256 (2026-12-10: content identical,
# file for file, to the GitHub mirror's v1.0.20250521 tag), unpacked into src/. dl/, src/, out/ = build products.
set -eu
D=$(cd "$(dirname "$0")" && pwd)
V=1.0.20250521
URL=https://git.zx2c4.com/wireguard-tools/snapshot/wireguard-tools-$V.tar.xz
SHA=61f520e7c1664ae9301fa36a2b8e90cf4680887a71f456c290d5d8b879f1e2e6
mkdir -p "$D/dl" "$D/src" "$D/out"
T=$D/dl/wireguard-tools.tar.xz
if [ ! -s "$T" ]; then curl -fsSL -o "$T.part" "$URL"; mv "$T.part" "$T"; fi
got=$(shasum -a 256 "$T" | cut -c1-64)
[ "$got" = "$SHA" ] || { echo "wg: $T has sha256 $got, want $SHA" >&2; rm -f "$T"; exit 1; }
[ -d "$D/src/wireguard-tools-$V/src" ] || tar -xJf "$T" -C "$D/src"
docker build -q -t u2ac-aa-build "$D/../aa-build" > /dev/null
docker run --rm -v "$D:/w" -w "/w/src/wireguard-tools-$V/src" -e V="$V" u2ac-aa-build sh -c '
  set -e
  python3 -m ziglang cc -target arm-linux-musleabihf -mcpu=cortex_a7 -mthumb -Os -std=gnu99 -D_GNU_SOURCE \
    -DRUNSTATEDIR="\"/run\"" -Iuapi/linux -ffunction-sections -fdata-sections -fno-unwind-tables \
    -fno-asynchronous-unwind-tables -static -Wl,--gc-sections -s -o /w/out/wg \
    config.c curve25519.c encoding.c genkey.c ipc.c pubkey.c set.c setconf.c show.c showconf.c terminal.c wg.c
'
ls -l "$D/out/wg"
