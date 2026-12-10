#!/bin/sh
# SPDX-License-Identifier: GPL-3.0-or-later
# mainline/pan/build.sh -> out/u2ac-pan: static armv7 musl (cortex-a7, Thumb-2), stripped. The dongle's Bluetooth
# PAN client (u2ac-home phone upload). zig cc from the u2ac-aa-build image, as for u2ac-certfetch.
# out/ is a build product (.gitignore).
set -eu
D=$(cd "$(dirname "$0")" && pwd)
mkdir -p "$D/out"
docker build -q -t u2ac-aa-build "$D/../aa-build" > /dev/null
docker run --rm -v "$D:/w" -w /w u2ac-aa-build sh -c '
  set -e
  python3 -m ziglang cc -target arm-linux-musleabihf -mcpu=cortex_a7 -mthumb -Os -Wall -Wextra -Werror \
    -ffunction-sections -fdata-sections -fno-unwind-tables -fno-asynchronous-unwind-tables \
    -static -Wl,--gc-sections -s -o out/u2ac-pan u2ac-pan.c
'
ls -l "$D/out/u2ac-pan"
