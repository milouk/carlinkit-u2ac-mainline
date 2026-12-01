#!/bin/sh
# SPDX-License-Identifier: GPL-3.0-or-later
# mainline/obd/test.sh: out/u2ac-obd against out/obd-fakecar (a pty that behaves like the WeAct USB2CANFD V2
# SLCAN firmware with a two-ECU fake car behind it), both under qemu in an armv7 image (default the
# selftest's rootfs image u2ac-rootfs:selftest; IMG=... to change). No network, no hardware.
# The fake logs every command it receives with a millisecond stamp; the cases assert on that log: nothing
# transmitted in listen mode, M1 before O, flow control to 0x7E0, request spacing, C at exit.
set -u
D=$(cd "$(dirname "$0")" && pwd)
IMG=${IMG:-u2ac-rootfs:selftest}
[ -x "$D/out/u2ac-obd" ] && [ -x "$D/out/obd-fakecar" ] || { echo "obd test: build first (build.sh)" >&2; exit 1; }
docker run --rm -i --platform linux/arm/v7 -v "$D/out:/b:ro" "$IMG" sh -s <<'EOF'
set -u
O=/b/u2ac-obd; F=/b/obd-fakecar; W=/tmp/w; mkdir -p $W
pass=0; failn=0
ok() { pass=$((pass + 1)); echo "PASS $1"; }
no() { failn=$((failn + 1)); echo "FAIL $1: $2"; }
chk() { if [ "$2" = 0 ]; then ok "$1"; else no "$1" "$3"; fi; }   # NAME RESULT(0 = pass) DETAIL
up() { cut -d. -f1 /proc/uptime; }
fake() { # start the fake car with options, DEV = its pty
	rm -f $W/pts $W/fake.log; $F --pts $W/pts --log $W/fake.log "$@" & FP=$!
	i=0; while [ ! -s $W/pts ] && [ $i -lt 100 ]; do usleep 50000; i=$((i + 1)); done
	DEV=$(cat $W/pts 2> /dev/null)
}
unfake() { kill $FP 2> /dev/null; wait $FP 2> /dev/null; }
cmds() { cut -d' ' -f2- $W/fake.log; }                     # what the adapter received, in order
reqs() { cmds | grep -E '^t7(DF|E[0-7])80[1-7]'; }         # OBD requests (single frame), not flow control
nreq() { reqs | wc -l | tr -d ' '; }
line() { cmds | grep -n -x "$1" | head -1 | cut -d: -f1; }  # first line number of an exact command
val() { printf '%s\n' "$o" | sed -n "s/^$1=//p" | head -1; }
gapmin() { grep -E '^[0-9]+ t7(DF|E[0-7])80[1-7]' $W/fake.log | awk '{ if (n) { d = $1 - p; if (m == "" || d < m) m = d } p = $1; n++ } END { print n + 0, m + 0 }'; }

# --- arguments and the transmit gate (nothing is sent) ---
o=$($O 2>&1); rc=$?
case $o in usage:*) chk "usage" "$([ $rc = 1 ]; echo $?)" "rc=$rc" ;; *) no "usage" "$o" ;; esac
o=$($O listen /dev/null 0 2>&1); rc=$?; chk "listen rejects 0 seconds" "$([ $rc = 1 ]; echo $?)" "rc=$rc"
o=$($O log /dev/null 2>&1); rc=$?; chk "log needs --out" "$([ $rc = 1 ]; echo $?)" "rc=$rc"
o=$($O query /nonexistent/tty 2>&1); rc=$?
case $o in *"cannot open"*) chk "missing device is an adapter error" "$([ $rc = 2 ]; echo $?)" "rc=$rc" ;; *) no "missing device" "$o" ;; esac
gate() { # NAME EXPECTED_RC EXPECTED_PREFIX ARGS...
	n=$1 erc=$2 eo=$3; shift 3; o=$($O selftest-send "$@" 2>&1); rc=$?
	case $o in "$eo"*) [ $rc = "$erc" ] && { ok "$n"; return; } ;; esac; no "$n" "rc=$rc out=$o"
}
gate "gate refuses mode 04 (clear codes)"   4 "refused: mode 04"                   04
gate "gate refuses UDS 22 (read by id)"      4 "refused: mode 22"                   22 F1 90
gate "gate refuses UDS 2E (write by id)"     4 "refused: mode 2E"                   2E F1 90 01
gate "gate refuses UDS 10 (session control)" 4 "refused: mode 10"                   10 03
gate "gate refuses mode 01 without a PID"    4 "refused: mode 01 takes"             01
gate "gate refuses a non-OBD id"             4 "refused: id 0x7A0"                  --id 7A0 01 0C
gate "gate refuses everything in listen mode" 4 "refused: listen mode"              --listen 01 0C
gate "gate refuses flow control out of turn" 4 "refused: flow control without"     fc
gate "gate allows flow control in turn"      0 "allowed t7E083000000000000000"      --expect 7E8 fc
gate "gate allows 01 0C"                     0 "allowed t7DF802010C0000000000"      01 0C
gate "gate allows 03"                        0 "allowed t7DF80103000000000000"      03
gate "gate allows 09 02"                     0 "allowed t7DF80209020000000000"      09 02

# --- listen: silent mode, never transmits ---
fake; s=$(up); o=$($O listen "$DEV" 3 2>&1); rc=$?; unfake
fr=$(val listen_frames); ids=$(val listen_ids); top=$(val listen_top)
chk "listen counts the bus traffic" "$([ $rc = 0 ] && [ "${ids:-0}" = 4 ] && [ "${fr:-0}" -ge 100 ] && case $top in '"201:'*) true ;; *) false ;; esac; echo $?)" "rc=$rc $o"
chk "listen never transmits a frame" "$([ "$(cmds | grep -c '^t')" = 0 ]; echo $?)" "$(cmds | grep '^t' | head -3)"
m1=$(line M1); o1=$(line O)
chk "listen sends M1 (silent) before O" "$([ -n "$m1" ] && [ -n "$o1" ] && [ "$m1" -lt "$o1" ]; echo $?)" "M1@$m1 O@$o1"
chk "listen at the default 500 kbit/s sends S6" "$(cmds | grep -qx S6; echo $?)" "$(cmds | head -6 | tr '\n' ' ')"
chk "listen closes the channel at exit" "$([ "$(cmds | tail -1)" = C ]; echo $?)" "last=$(cmds | tail -1)"
fake; o=$($O listen "$DEV" 1 --bitrate 125 2>&1); rc=$?; unfake
chk "listen --bitrate 125 sends S4" "$([ $rc = 0 ] && cmds | grep -qx S4 && ! cmds | grep -qx S6; echo $?)" "rc=$rc $(cmds | head -6 | tr '\n' ' ')"

# --- query against a clean adapter ---
fake; o=$($O query "$DEV" 2>&1); rc=$?; unfake; cp $W/fake.log $W/q.log
chk "query exits 0" "$([ $rc = 0 ]; echo $?)" "rc=$rc $o"
chk "query reads the live values" "$([ "$(val obd_coolant_c)" = 88 ] && [ "$(val obd_rpm)" = 812 ] && [ "$(val obd_speed_kmh)" = 0 ] && [ "$(val obd_intake_c)" = 25 ] && [ "$(val obd_maf_gs)" = 3.21 ] && [ "$(val obd_fuel_pct)" = 63.1 ] && [ "$(val obd_voltage_v)" = 14.12 ] && [ "$(val obd_oil_c)" = 90 ]; echo $?)" "$o"
chk "query decodes stored DTCs (P/U/B, multi-frame)" "$([ "$(val obd_dtc_stored)" = '"P0420 U0100 B1234"' ]; echo $?)" "$(val obd_dtc_stored)"
chk "query merges the pending DTC of the 2nd ECU (C)" "$([ "$(val obd_dtc_pending)" = '"C0035"' ]; echo $?)" "$(val obd_dtc_pending)"
chk "query reads MIL and the DTC count" "$([ "$(val obd_mil)" = 1 ] && [ "$(val obd_dtc_count)" = 3 ]; echo $?)" "mil=$(val obd_mil) n=$(val obd_dtc_count)"
chk "query reads the VIN (multi-frame)" "$([ "$(val obd_vin)" = 1FAKEVIN123456789 ]; echo $?)" "vin=$(val obd_vin)"
chk "query sends flow control to 0x7E0" "$(cmds | grep -q '^t7E0830000'; echo $?)" "$(cmds | grep '^t7E0' | head -3)"
chk "query merges two ECUs" "$([ "$(val obd_ecus)" = 7E8,7E9 ]; echo $?)" "ecus=$(val obd_ecus)"
chk "query never asks for an unsupported PID (46)" "$(! reqs | grep -qE '^t7(DF|E[0-7])8020146' && ! printf '%s\n' "$o" | grep -q '^obd_ambient_c='; echo $?)" "$(reqs | grep 0146)"
m0=$(line M0); a0=$(line A0); o1=$(line O)
chk "query sends M0 and A0 before O" "$([ -n "$m0" ] && [ -n "$a0" ] && [ -n "$o1" ] && [ "$m0" -lt "$o1" ] && [ "$a0" -lt "$o1" ]; echo $?)" "M0@$m0 A0@$a0 O@$o1"
chk "query closes the channel at exit" "$([ "$(cmds | tail -1)" = C ]; echo $?)" "last=$(cmds | tail -1)"
set -- $(gapmin)
chk "query requests are >= 45 ms apart at the adapter" "$([ "$1" -ge 10 ] && [ "$2" -ge 45 ]; echo $?)" "requests=$1 min_gap=${2}ms"
chk "query sees no bad lines on a clean adapter" "$([ "$(val obd_bad_lines)" = 0 ]; echo $?)" "bad=$(val obd_bad_lines)"
chk "nothing but modes 01/03/07/09 and flow control was sent" "$(! cmds | grep '^t' | grep -vE '^t7(DF|E[0-7])80[12](01|03|07|09)|^t7E0830000' | grep -q .; echo $?)" "$(cmds | grep '^t' | grep -vE '^t7(DF|E[0-7])80[12](01|03|07|09)|^t7E0830000' | head -3)"

# --- faults ---
fake --garbage; o=$($O query "$DEV" 2>&1); rc=$?; unfake
chk "garbage and timestamps are tolerated" "$([ $rc = 0 ] && [ "$(val obd_rpm)" = 812 ] && [ "$(val obd_vin)" = 1FAKEVIN123456789 ] && [ "$(val obd_dtc_stored)" = '"P0420 U0100 B1234"' ] && [ "$(val obd_bad_lines)" -gt 0 ]; echo $?)" "rc=$rc $o"
fake --pending 3; o=$($O query "$DEV" 2>&1); rc=$?; unfake
chk "response pending (0x78) is waited for" "$([ $rc = 0 ] && [ "$(val obd_rpm)" = 812 ]; echo $?)" "rc=$rc rpm=$(val obd_rpm)"
fake --pending 99; s=$(up); o=$($O query "$DEV" 2>&1); rc=$?; e=$(( $(up) - s )); unfake
chk "endless response pending is capped" "$([ $rc = 0 ] && [ -z "$(val obd_rpm)" ] && [ "$(val obd_coolant_c)" = 88 ] && [ $e -le 10 ]; echo $?)" "rc=$rc after ${e}s rpm=$(val obd_rpm)"
fake --mute; s=$(up); o=$($O query "$DEV" 2>&1); rc=$?; e=$(( $(up) - s )); unfake
chk "a silent car: exit 3 quickly, at most 2 requests" "$([ $rc = 3 ] && [ $e -le 4 ] && [ "$(nreq)" -le 2 ] && [ "$(cmds | tail -1)" = C ]; echo $?)" "rc=$rc after ${e}s requests=$(nreq)"
fake --bel; o=$($O query "$DEV" 2>&1); rc=$?; unfake
chk "transmit errors (BEL): exit 2, at most 2 requests" "$([ $rc = 2 ] && [ "$(nreq)" -le 2 ]; echo $?)" "rc=$rc requests=$(nreq) $o"

# --- log ---
fake --vary; rm -f $W/sum* $W/state*
$O log "$DEV" --out $W/sum --state $W/state --interval-ms 500 --summary-s 1 --dtc-s 2 2> $W/log.err & LP=$!
sleep 3; mid=$(cat $W/sum 2> /dev/null); sleep 3; kill -TERM $LP; wait $LP; rc=$?; unfake
o=$(cat $W/sum 2> /dev/null)
chk "log rewrites a complete summary while running" "$(printf '%s\n' "$mid" | grep -qx obd_end=running && [ "$(printf '%s\n' "$mid" | tail -1)" = obd_complete=1 ]; echo $?)" "$mid"
chk "log writes the final summary at SIGTERM" "$([ $rc = 0 ] && [ "$(val obd_end)" = signal ] && [ "$(val obd_samples)" -ge 2 ] && [ "$(printf '%s\n' "$o" | tail -1)" = obd_complete=1 ]; echo $?)" "rc=$rc $o $(cat $W/log.err)"
cmin=$(val obd_coolant_min_c); cmax=$(val obd_coolant_max_c); fs=$(val obd_fuel_start_pct); fe=$(val obd_fuel_end_pct)
chk "log keeps min/max/start/end" "$([ -n "$cmin" ] && [ "$cmin" -lt "$cmax" ] && [ "$(val obd_rpm_max)" -gt 800 ] && [ -n "$(val obd_voltage_min_v)" ] && awk -v a="$fs" -v b="$fe" 'BEGIN { exit !(a >= b) }'; echo $?)" "$o"
chk "log carries the DTCs and VIN in the summary" "$([ "$(val obd_dtc_stored)" = '"P0420 U0100 B1234"' ] && [ "$(val obd_vin)" = 1FAKEVIN123456789 ]; echo $?)" "$o"
chk "log leaves no temp files" "$([ ! -e $W/sum.tmp ] && [ ! -e $W/state.tmp ]; echo $?)" "$(ls $W)"
chk "log writes the live state file" "$(grep -q '^obd_rpm=' $W/state && grep -qx obd_complete=1 $W/state; echo $?)" "$(cat $W/state 2> /dev/null)"
chk "log re-checks the DTCs periodically" "$([ "$(reqs | grep -c '^t7DF80103')" -ge 2 ]; echo $?)" "03 requests=$(reqs | grep -c '^t7DF80103')"
set -- $(gapmin)
chk "log keeps its 100 ms request gap" "$([ "$1" -ge 20 ] && [ "$2" -ge 90 ]; echo $?)" "requests=$1 min_gap=${2}ms"
chk "log closes the channel at exit" "$([ "$(cmds | tail -1)" = C ]; echo $?)" "last=$(cmds | tail -1)"
fake --vanish-after 2500; rm -f $W/sum2*; s=$(up)
o=$($O log "$DEV" --out $W/sum2 2>&1); rc=$?; e=$(( $(up) - s )); unfake; o=$(cat $W/sum2 2> /dev/null)
chk "log exits cleanly when the adapter vanishes" "$([ $rc = 0 ] && [ $e -le 6 ] && [ "$(val obd_end)" = device_gone ] && [ ! -e $W/sum2.tmp ] && [ "$(printf '%s\n' "$o" | tail -1)" = obd_complete=1 ]; echo $?)" "rc=$rc after ${e}s $o"
fake --mute; rm -f $W/sum3*
$O log "$DEV" --out $W/sum3 --summary-s 1 2> /dev/null & LP=$!; sleep 6; kill -TERM $LP; wait $LP; unfake; o=$(cat $W/sum3 2> /dev/null)
chk "log backs off when the car is silent" "$([ "$(nreq)" -le 3 ] && [ "$(val obd_state)" = backoff ]; echo $?)" "requests=$(nreq) $o"
fake --bel; rm -f $W/sum4*
$O log "$DEV" --out $W/sum4 --summary-s 1 2> /dev/null & LP=$!; sleep 6; kill -TERM $LP; wait $LP; unfake; o=$(cat $W/sum4 2> /dev/null)
chk "log backs off on transmit errors" "$([ "$(nreq)" -le 3 ] && [ "$(val obd_state)" = backoff ] && [ "$(val obd_txerr)" -ge 1 ]; echo $?)" "requests=$(nreq) $o"

echo "obd: pass=$pass fail=$failn"; [ $failn = 0 ]
EOF
