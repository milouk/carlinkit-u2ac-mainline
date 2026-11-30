#!/bin/sh
# SPDX-License-Identifier: GPL-3.0-or-later
# mainline/certfetch/test.sh: out/u2ac-certfetch under qemu (an armv7 image, default the selftest's rootfs
# image u2ac-rootfs:selftest; IMG=... to change). Network needed for the get cases (raw.githubusercontent.com).
# The real car-side cert + key are read from mainline/keys/aa-proxy-rs (private, never published) and the old
# expired one from this repo's history; both only into a temp dir that is removed. A throwaway self-signed
# O=CarService cert covers the "not signed by the Google root" case.
set -u
D=$(cd "$(dirname "$0")" && pwd)
K=$D/../keys/aa-proxy-rs
IMG=${IMG:-u2ac-rootfs:selftest}
T=$(mktemp -d)
trap 'rm -rf "$T"' EXIT INT TERM
[ -x "$D/out/u2ac-certfetch" ] || { echo "certfetch test: build first (build.sh)" >&2; exit 1; }
(umask 077
 openssl req -x509 -newkey rsa:2048 -nodes -keyout "$T/fake.key" -out "$T/fake.pem" -days 30 \
     -subj "/C=US/ST=California/L=Mountain View/O=CarService" > /dev/null 2>&1
 git -C "$D" show 181b538:mainline/keys/aa-proxy-rs/md_cert.pem > "$T/old.pem" 2> /dev/null
 git -C "$D" show 181b538:mainline/keys/aa-proxy-rs/md_key.pem > "$T/old.key" 2> /dev/null
 if [ -s "$K/md_cert.pem" ] && [ -s "$K/md_key.pem" ]; then cp "$K/md_cert.pem" "$T/new.pem"; cp "$K/md_key.pem" "$T/new.key"; fi)
chmod 644 "$T"/*.pem 2> /dev/null; chmod 644 "$T"/*.key 2> /dev/null   # the container runs as another uid
docker run --rm --platform linux/arm/v7 -v "$D/out:/b:ro" -v "$T:/t:ro" -e NOW="$(date +%s)" "$IMG" sh -c '
pass=0; failn=0
t() { # NAME EXPECTED_RC EXPECTED_OUTPUT_PREFIX CMD...
    n=$1 erc=$2 eo=$3; shift 3
    o=$("$@" 2>&1); rc=$?
    case $o in "$eo"*) [ $rc = "$erc" ] && { pass=$((pass + 1)); return; } ;; esac
    failn=$((failn + 1)); echo "FAIL $n: rc=$rc out=$o"
}
F=/b/u2ac-certfetch; R=https://raw.githubusercontent.com/iscle/android-auto-certificates/main/android-auto/latest
t "usage"              1 "usage:"                         $F
t "bad timeout 0"      1 "fail bad --timeout"             $F get $R/metadata.json /tmp/x --timeout 0
t "bad timeout 999"    1 "fail bad --timeout"             $F get $R/metadata.json /tmp/x --timeout 999
t "http refused"       1 "fail bad url"                   $F get http://example.com/x /tmp/x
t "self-signed"        2 "fail not signed by the pinned"  $F verify /t/fake.pem /t/fake.key --now $NOW
if [ -s /t/new.pem ]; then
    t "info new"          0 "notafter=1804127344 serial=2814B7BDAFE1E3" $F info /t/new.pem
    t "verify new"        0 "ok notafter=1804127344 serial=2814B7BDAFE1E3" $F verify /t/new.pem /t/new.key --now $NOW --min-days 14
    t "verify min-days"   2 "fail expires in"                $F verify /t/new.pem /t/new.key --now $NOW --min-days 500
    [ -s /t/old.key ] && t "key mismatch" 2 "fail private key does not match" $F verify /t/new.pem /t/old.key --now $NOW
else echo "(no mainline/keys: real-cert cases skipped)"; fi
[ -s /t/old.pem ] && t "verify old expired" 2 "fail expired" $F verify /t/old.pem /t/old.key --now $NOW
# network: a verified fetch prints date= first, then ok; a host whose root is not embedded is refused
o=$($F get $R/metadata.json /tmp/meta.json --timeout 20 2>&1); rc=$?
case $o in date=1[0-9]*"
ok bytes="*) [ $rc = 0 ] && grep -q "\"kind\": \"carservice\"" /tmp/meta.json && pass=$((pass + 1)) || { failn=$((failn + 1)); echo "FAIL get: rc=$rc $o"; } ;;
*) failn=$((failn + 1)); echo "FAIL get: rc=$rc out=$o" ;; esac
t "root not embedded"  2 "fail server certificate rejected" $F get https://github.com/ /tmp/gh --timeout 20
t "404 after date"     2 "date="                          $F get $R/no-such-file /tmp/nf --timeout 20
[ ! -e /tmp/nf ] && [ ! -e /tmp/nf.tmp ] && pass=$((pass + 1)) || { failn=$((failn + 1)); echo "FAIL 404 left a file"; }
s=$(cut -d. -f1 /proc/uptime); o=$($F get https://192.0.2.1/x /tmp/to --timeout 3 2>&1); rc=$?; e=$(( $(cut -d. -f1 /proc/uptime) - s ))
[ $rc = 4 ] && [ $e -le 6 ] && pass=$((pass + 1)) || { failn=$((failn + 1)); echo "FAIL --timeout 3: rc=$rc after ${e}s: $o"; }
echo "certfetch: pass=$pass fail=$failn"; [ $failn = 0 ]
'
