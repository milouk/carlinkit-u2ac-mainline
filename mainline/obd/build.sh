#!/bin/sh
# SPDX-License-Identifier: GPL-3.0-or-later
# mainline/obd/build.sh [EXTRA_CFLAGS...] -> out/u2ac-obd (the dongle's read-only OBD-II logger for an SLCAN
# USB-CAN adapter such as the WeAct USB2CANFD V2) and out/obd-fakecar (its test double, test.sh only, never
# shipped). Static armv7 musl (cortex-a7, Thumb-2), stripped, built with zig cc from the u2ac-aa-build image
# (python3 -m ziglang), as mainline/certfetch. No third-party code. out/ is a build product (.gitignore).
set -eu
D=$(cd "$(dirname "$0")" && pwd)
mkdir -p "$D/out"
docker build -q -t u2ac-aa-build "$D/../aa-build" > /dev/null
docker run --rm -v "$D:/w" -w /w -e EXTRA="$*" u2ac-aa-build sh -c '
  set -e
  for p in u2ac-obd obd-fakecar; do
    python3 -m ziglang cc -target arm-linux-musleabihf -mcpu=cortex_a7 -mthumb -Os -fno-sanitize=all \
      -ffunction-sections -fdata-sections -fno-unwind-tables -fno-asynchronous-unwind-tables \
      -Wall -Wextra -Werror -Wno-unused-parameter $EXTRA \
      -static -Wl,--gc-sections -s -o out/$p $p.c
  done
'
for p in u2ac-obd obd-fakecar; do
  printf '%s %s bytes sha256 %s\n' "$p" "$(wc -c < "$D/out/$p" | tr -d ' ')" "$(shasum -a 256 "$D/out/$p" | cut -c1-64)"
done
file "$D/out/u2ac-obd" 2> /dev/null || true
