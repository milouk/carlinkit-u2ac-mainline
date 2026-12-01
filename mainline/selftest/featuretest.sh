#!/bin/sh
# u2ac-aa in the image: the relay settings aa_conf writes (companion off, Bluetooth visibility, the capture's packet
# log), the capture digest from a crafted relay log (as aa-proxy-rs writes it, colour codes included), the hotspot
# auto-join check (hostapd log, ARP and TCP tables as files), the pairing window (btmgmt stubbed). Run by run.sh.
set -u
pass=0; failn=0
chk() { if [ "$2" = "$3" ]; then pass=$((pass + 1)); else failn=$((failn + 1)); echo "FAIL $1: got '$2' want '$3'"; fi; }
has() { if grep -q -e "$2" "$3" 2> /dev/null; then pass=$((pass + 1)); else failn=$((failn + 1)); echo "FAIL $1: no '$2' in $3"; fi; }
hasnt() { if grep -q -e "$2" "$3" 2> /dev/null; then failn=$((failn + 1)); echo "FAIL $1: '$2' in $3"; else pass=$((pass + 1)); fi; }
mk() { rm -f "$1"; printf '#!/bin/sh\n%s\n' "$2" > "$1"; chmod +x "$1"; }
mkdir -p /run/persist /run/log /run/aa-etc /run/varlib/bluetooth /stub
mk /usr/sbin/persist 'echo "persist $*" >> /run/stub.calls'
C=/run/aa-etc/config.toml
# v KEY: the value aa_conf left on KEY's line (comment cut off)
v() { sed -n "s/^[[:space:]]*$1[[:space:]]*=[[:space:]]*\([^[:space:]#]*\).*/\1/p" $C; }
n() { ls "$@" 2> /dev/null | wc -l; }
keys() { for k in hu_cert hu_key md_cert md_key; do echo "test $k" > /run/aa-etc/$k.pem; done; }
pair() { mkdir -p /run/varlib/bluetooth/38:BA:B0:11:22:33/AA:BB:CC:DD:EE:01; printf '[General]\nName=Pixel\n[LinkKey]\nKey=00\n' > /run/varlib/bluetooth/38:BA:B0:11:22:33/AA:BB:CC:DD:EE:01/info; }
fresh() {
    rm -rf /run/persist/* /run/varlib/bluetooth/* /run/aa-etc/*.pem /run/u2ac-capture-on /run/u2ac-mitm-on
    cp /usr/share/u2ac/aa-proxy-rs.config.toml $C; : > /run/log/u2ac-aa.log; : > /run/stub.calls
}

# A. relay settings
fresh; u2ac-aa conf
chk "A: companion vendor channel off" "$(v add_vendor_channel)" false
chk "A: companion Bluetooth off" "$(v enable_companion_bt)" false
chk "A: no phone paired = visible" "$(v advertise)" true
chk "A: packet log off" "$(v pkt_debug) $(v pkt_debug_filter_enabled) $(v pkt_debug_filter_stages) $(v pkt_debug_filter_max_payload_bytes)" 'false false "" 2048'
has "A: the line's comment stays" '^  advertise = true   # U2AC' $C
fresh; pair; u2ac-aa conf
chk "A: a paired phone = hidden" "$(v advertise)" false
has "A: said hidden" 'Bluetooth: hidden' /run/log/u2ac-aa.log
: > /run/persist/u2ac-bt-visible; u2ac-aa conf
chk "A: always visible switch" "$(v advertise)" true
fresh; : > /run/persist/u2ac-capture; u2ac-aa conf
chk "A: capture without MITM records nothing" "$(v pkt_debug) $(n /run/u2ac-capture-on)" "false 0"
has "A: capture waits for MITM" 'capture: waiting for a start with MITM on' /run/log/u2ac-aa.log
keys; : > /run/persist/u2ac-mitm; u2ac-aa conf
chk "A: capture with MITM: packet log on" "$(v pkt_debug) $(v pkt_debug_filter_enabled)" "true true"
chk "A: capture filters" "$(v pkt_debug_filter_stages) $(v pkt_debug_filter_service_kinds) $(v pkt_debug_filter_exclude_message_ids) $(v pkt_debug_filter_max_payload_bytes)" \
    '"decrypted_input" "control,sensor_source,input_source" "0x000b,0x000c" 64'
chk "A: capture marker" "$(n /run/u2ac-capture-on)" 1
chk "A: hexdump stays off" "$(v hexdump_level)" '"Disabled"'
rm -f /run/persist/u2ac-capture; u2ac-aa conf
chk "A: capture off restores the defaults" "$(v pkt_debug) $(v pkt_debug_filter_stages) $(v pkt_debug_filter_service_kinds) $(v pkt_debug_filter_max_payload_bytes) $(n /run/u2ac-capture-on)" 'false "" "" 2048 0'
chk "A: MITM untouched" "$(v mitm)" true
# a config.toml saved by the web UI before these settings existed: they are added with our values
fresh; printf '# old\n  ssid = "AutoKit"\n  mitm = false\n' > $C; pair; u2ac-aa conf
chk "A: old config gets the keys" "$(v add_vendor_channel) $(v enable_companion_bt) $(v advertise) $(v pkt_debug)" "false false false false"
chk "A: each key once" "$(grep -c 'advertise' $C) $(grep -c 'pkt_debug =' $C)" "1 1"

# B. the capture digest
E=$(printf '\033')
L=/run/log/aa-proxy-rs.log
ts() { printf '1970-01-01, 00:01:%02d.%03d %s[34m[INFO]%s[0m ' "$1" "$2" "$E" "$E"; }
pk() { # pk SEC MS ID NAME KIND: a packet header line and its decoded block (BODY lines on stdin)
    ts "$1" "$2"; echo "message_id = $3, Some($4), channel=0x0$((${1} % 9)), service_kind=$5"
    ts "$1" "$(($2 + 1))"; echo; echo "proto {"; cat; echo "}"
}
{
    ts 1 0; echo "${E}[3m${E}[90m proxy: ${E}[0m ♾️ Starting to proxy data between HU and MD..."
    printf '  head_unit_name: "SYNC3"\n  make: "Ford"\n  services {\n    id: 1\n  }\n' | pk 2 0 0006 MESSAGE_SERVICE_DISCOVERY_RESPONSE control
    printf '  keycodes: 65538\n  keycodes: 87\n' | pk 3 0 8002 INPUT_MESSAGE_KEY_BINDING_REQUEST input_source
    printf '  small_icon: "\\211PNG\\r\\n"\n  label_text: "Android"\n' | pk 3 5 0005 MESSAGE_SERVICE_DISCOVERY_REQUEST control
    for i in 1 2 3; do printf '  location_data {\n    latitude_e7: 1\n  }\n' | pk 4 $i 8003 SENSOR_MESSAGE_BATCH sensor_source; done
    for i in 1 2; do printf '  night_mode_data {\n    night_mode: true\n  }\n' | pk 5 $i 8003 SENSOR_MESSAGE_BATCH sensor_source; done
    i=0; while [ $i -lt 45 ]; do printf '  timestamp: %d\n  key_event {\n    keys {\n      keycode: 87\n      down: true\n    }\n  }\n' $i | pk 6 $i 8001 INPUT_MESSAGE_INPUT_REPORT input_source; i=$((i + 1)); done
    ts 7 0; echo "${E}[3m${E}[90m proxy: ${E}[0m ⌛ session time: 2m 1s"
} > $L
echo '{"services":[{"id":1,"sensorSourceService":{"sensors":[{"sensorType":"LOCATION"},{"sensorType":"NIGHT_MODE"}]}}]}' > /run/sdr.json
CAP_SDR=/run/sdr.json u2ac-aa capture-extract > /run/cap.out; rc=$?
chk "B: SDR seen = 0" "$rc" 0
has "B: the SDR JSON" '"sensorType":"NIGHT_MODE"' /run/cap.out
has "B: SDR packet decoded" '^  make: "Ford"' /run/cap.out
has "B: packet time kept" '^00:01:02.000 message_id = 0006, Some(MESSAGE_SERVICE_DISCOVERY_RESPONSE)' /run/cap.out
has "B: key binding" '^  keycodes: 65538' /run/cap.out
has "B: the phone's request kept" '^  label_text: "Android"' /run/cap.out
hasnt "B: its icons left out" 'small_icon' /run/cap.out
chk "B: 2 location batches of 3" "$(grep -c '^  location_data {' /run/cap.out)" 2
chk "B: 2 night-mode batches" "$(grep -c '^  night_mode_data {' /run/cap.out)" 2
chk "B: input up to 40" "$(grep -c 'INPUT_MESSAGE_INPUT_REPORT), channel' /run/cap.out)" 40
has "B: counted all input" '^45 input_source/INPUT_MESSAGE_INPUT_REPORT$' /run/cap.out
has "B: counted all batches" '^5 sensor_source/SENSOR_MESSAGE_BATCH$' /run/cap.out
hasnt "B: no colour codes" "$E" /run/cap.out
hasnt "B: other log lines left out" 'Starting to proxy' /run/cap.out
chk "B: the record file" "$(cmp -s /run/cap.out /run/u2ac-capture.txt && echo same)" same
CAP_SDR=/run/none.json u2ac-aa capture-extract > /dev/null; chk "B: no SDR = 1" "$?" 1
# a huge log: the digest stays bounded
i=0; while [ $i -lt 3000 ]; do printf '  x%d: %d\n' $i $i; i=$((i + 1)); done | pk 8 0 8003 SENSOR_MESSAGE_BATCH sensor_source >> $L
i=0; while [ $i -lt 400 ]; do printf '  f%d {\n  }\n' $i | pk 9 $((i % 999)) 8003 SENSOR_MESSAGE_BATCH sensor_source; i=$((i + 1)); done >> $L
CAP_SDR=/run/sdr.json u2ac-aa capture-extract > /run/cap.out
chk "B: bounded" "$([ "$(wc -c < /run/cap.out)" -le 82944 ] && echo yes)" yes

# C. the hotspot auto-join check (AJ_UP = uptime now, AJ_ARP/AJ_TCP = the kernel tables)
rm -rf /run/u2ac-aj /run/persist/u2ac-autojoin; : > /run/log/u2ac-aa.log
H=/run/log/hostapd.log
printf 'wlan0: AP-ENABLED\nwlan0: AP-STA-CONNECTED AA:BB:CC:00:00:01\nwlan0: AP-STA-CONNECTED aa:bb:cc:00:00:02\nwlan0: AP-STA-CONNECTED aa:bb:cc:00:00:03\n' > $H
printf 'IP address       HW type     Flags       HW address            Mask     Device\n10.0.0.11        0x1         0x2         aa:bb:cc:00:00:01     *        wlan0\n10.0.0.12        0x1         0x2         aa:bb:cc:00:00:02     *        wlan0\n10.0.0.13        0x1         0x2         aa:bb:cc:00:00:03     *        wlan0\n' > /run/arp
# .11 in an Android Auto session (5288), .12 opened the web page (80, TIME_WAIT), .13 nothing
printf '  sl  local_address rem_address   st\n   0: 0100000A:14A8 0B00000A:C350 01 0\n   1: 0100000A:0050 0C00000A:D000 06 0\n   2: 0100000A:0016 6400A8C0:D001 01 0\n' > /run/tcp
export AJ_ARP=/run/arp AJ_TCP=/run/tcp
AJ_UP=100 u2ac-aa autojoin-check
chk "C: used ones dropped, the idle one waits" "$(cat /run/u2ac-aj/pend)" "aa:bb:cc:00:00:03 100"
chk "C: nothing flagged yet" "$(n /run/persist/u2ac-autojoin)" 0
echo 1796000000 > /run/u2ac-clock
AJ_UP=159 u2ac-aa autojoin-check; chk "C: not before 60 s" "$(n /run/persist/u2ac-autojoin)" 0
AJ_UP=160 u2ac-aa autojoin-check
chk "C: idle 60 s = auto-join" "$(cat /run/persist/u2ac-autojoin 2> /dev/null)" "1 1796000160"
has "C: said" 'joined the hotspot and used nothing for 60 s' /run/log/u2ac-aa.log
has "C: only the end of its address" '(..00:00:03)' /run/log/u2ac-aa.log
chk "C: pending emptied" "$(cat /run/u2ac-aj/pend)" ""
# a station that never got an address
echo 'wlan0: AP-STA-CONNECTED aa:bb:cc:00:00:04' >> $H
AJ_UP=200 u2ac-aa autojoin-check; AJ_UP=261 u2ac-aa autojoin-check
chk "C: no address, nothing used = counted" "$(cut -d' ' -f1 /run/persist/u2ac-autojoin)" 2
# the log cut shorter: carries on from its new end, the old joins are not read again
tail -c 60 $H > /run/h.cut && cat /run/h.cut > $H
AJ_UP=300 u2ac-aa autojoin-check; AJ_UP=400 u2ac-aa autojoin-check
chk "C: cut log not re-read" "$(cut -d' ' -f1 /run/persist/u2ac-autojoin) $(cat /run/u2ac-aj/pend)" "2 "
unset AJ_ARP AJ_TCP

# D. the pairing window (btmgmt and a running bluetoothd stubbed)
: > /run/log/u2ac-aa.log; : > /run/stub.calls
u2ac-aa pair-window 120 > /run/pw.out; rc=$?
chk "D: refused without bluetoothd" "$rc $(cat /run/pw.out)" "1 Bluetooth is not running"
mk /stub/bluetoothd 'while :; do sleep 1; done'; /stub/bluetoothd & BP=$!
mk /usr/bin/btmgmt 'echo "btmgmt $*" >> /run/stub.calls; echo "hci0 Set Discoverable complete, settings: powered connectable discoverable"'
u2ac-aa pair-window 120 > /run/pw.out; rc=$?
chk "D: visible" "$rc $(cat /run/pw.out)" "0 visible for 120 s"
has "D: btmgmt discoverable with the kernel's timeout" '^btmgmt -i hci0 discov yes 120$' /run/stub.calls
has "D: said" 'Bluetooth: visible for 120 s' /run/log/u2ac-aa.log
u2ac-aa pair-window 'x;id' > /dev/null; has "D: bad seconds = 120" '^btmgmt -i hci0 discov yes 120$' /run/stub.calls
mk /usr/bin/btmgmt 'echo "Set Discoverable for hci0 failed with status 0x0b (Rejected)"'
u2ac-aa pair-window 60 > /run/pw.out; rc=$?
chk "D: a refusal is a failure" "$rc $(cat /run/pw.out)" "1 could not make it visible"
has "D: refusal logged" 'pairing window FAILED' /run/log/u2ac-aa.log
kill $BP 2> /dev/null

# E. the capture switch by hand
rm -f /run/persist/u2ac-capture /run/persist.sig; : > /run/stub.calls
u2ac-aa capture on > /dev/null; chk "E: on" "$(n /run/persist/u2ac-capture)" 1
has "E: to flash" '^persist save' /run/stub.calls
u2ac-aa capture off > /dev/null; chk "E: off" "$(n /run/persist/u2ac-capture)" 0
u2ac-aa capture bogus > /dev/null 2>&1; chk "E: usage" "$?" 2

# F. capture show: the capture section of the newest capture slot in the flight log (a fake 'rootfs' MTD as dry.sh
# lays it out: squashfs header with bytes_used 10326016, the 1 MiB area at its end, 128 KiB slots)
export MTD_SYS=/fake/mtdsys MTD_DEV=/fake/mtddev
mkdir -p $MTD_SYS/mtd3 $MTD_DEV; echo rootfs > $MTD_SYS/mtd3/name; echo 12976128 > $MTD_SYS/mtd3/size; echo 65536 > $MTD_SYS/mtd3/erasesize
tr '\000' '\377' < /dev/zero | head -c 12976128 > $MTD_DEV/mtd3
printf 'hsqs' | dd of=$MTD_DEV/mtd3 conv=notrunc 2> /dev/null
printf '\000\220\235\000\000\000\000\000' | dd of=$MTD_DEV/mtd3 bs=1 seek=40 conv=notrunc 2> /dev/null
slot() { # slot I SEQ WHY TEXT: a slot as fl_write writes it
    printf '%s\n' "$4" | gzip -c > /run/s.gz
    h="U2AC-FLIGHTLOG 1 seq=$2 up=10 why=$3 bytes=$(wc -c < /run/s.gz)"
    { echo "$h"; head -c $((512 - ${#h} - 1)) /dev/zero; cat /run/s.gz; } \
        | dd of=$MTD_DEV/mtd3 bs=512 seek=$(((11927552 + $1 * 131072) / 512)) conv=notrunc 2> /dev/null
}
u2ac-aa capture show > /dev/null 2>&1; chk "F: none yet" "$?" 1
slot 1 3 capture "$(printf '=== status\nx\n=== capture\nOLD\n=== usb: x')"
slot 2 4 periodic "$(printf '=== capture\nNOT A CAPTURE SLOT')"
slot 3 5 capture "$(printf '=== metrics\nm 1\n=== capture\nu2ac capture: up 1 s\n--- service discovery response\n{"a":1}\n=== usb: configured\n=== tcp')"
u2ac-aa capture show > /run/cs.out
chk "F: the newest capture's section only" "$(cat /run/cs.out)" "$(printf 'u2ac capture: up 1 s\n--- service discovery response\n{"a":1}')"
echo "feature: pass=$pass fail=$failn"
