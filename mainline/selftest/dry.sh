#!/bin/sh
# dry run of the image's u2ac-aa start: real script, stubbed hardware (insmod, iw, btmgmt, hostapd, ...),
# fake /sys on tmpfs. Needs a --privileged armv7 container of the rootfs. SCEN=car|carncm|computer|dev|carhome
# (carhome: a car start near home with the home upload set up and one flight-log slot not sent yet)
set -u
SCEN=${SCEN:-car}
# tests the u2ac-aa / radio-lib.sh baked into the image (no copies from the repo)
mkdir -p /run/persist /run/log /run/varlib /run/dropbear /fake
: > /run/persist.loaded
[ "$SCEN" = dev ] && : > /run/persist/u2ac-dev
# the hands-free guard's off switch (car: on by default, carncm: switched off)
[ "$SCEN" = carncm ] && : > /run/persist/u2ac-hfp-guard-off
# MITM: carncm has the switch on but no keys (stays passthrough), carhome has both (and screen density 130)
[ "$SCEN" = carncm ] && : > /run/persist/u2ac-mitm
# a phone paired on an earlier boot (persisted link key): state_restore must put it in known_devices
mkdir -p /run/persist/bluetooth/38:BA:B0:AA:BB:CC/11:22:33:44:55:66
printf '[General]\nName=Pixel\n\n[LinkKey]\nKey=00112233445566778899AABBCCDDEEFF\nType=4\n' \
    > /run/persist/bluetooth/38:BA:B0:AA:BB:CC/11:22:33:44:55:66/info
# XSCEN=hidden: BlueZ's adapter settings as aa-proxy-rs's advertise left them: discoverable, no timeout (restored at
# bluetoothd start). Own scenario: the reset at boot is one real change to save, which the idle-save count would see
[ "${XSCEN:-}" = hidden ] && printf '[General]\nDiscoverable=true\nDiscoverableTimeout=0\nAlias=AutoKit\n' \
    > /run/persist/bluetooth/38:BA:B0:AA:BB:CC/settings
# fake sysfs
mount -t tmpfs none /sys
mkdir -p /sys/devices/system/cpu/cpu0/cpufreq /sys/devices/system/cpu/cpufreq/ondemand /sys/module/firmware_class/parameters /sys/class/net/usb0 /sys/class/bluetooth
echo performance > /sys/devices/system/cpu/cpu0/cpufreq/scaling_governor; echo 0 > /sys/devices/system/cpu/cpufreq/ondemand/up_threshold
mkdir -p /sys/devices/system/cpu/cpu0/cpuidle/state2; echo 1 > /sys/devices/system/cpu/cpu0/cpuidle/state2/disable
echo 0 > /sys/class/net/usb0/carrier; [ "$SCEN" = computer ] && echo 1 > /sys/class/net/usb0/carrier
# the boot's USB probe verdict (rcS board_usb_probe, tested by probe.sh): car = AOA seen, NCM never up;
# carncm = no AOA within the window (a car waiting for the driver) so NCM came up: u2ac-aa must take it off
case $SCEN in car | carhome) v=car ;; computer | carncm) v=noaoa ;; dev) v=dev ;; esac
echo "$v" > /run/u2ac-usbprobe
echo "u2ac-usbprobe: test verdict $v" > /run/log/u2ac-usbprobe.log
if [ "$v" != car ]; then
    mkdir -p /sys/kernel/config/usb_gadget/baseline; echo ci_hdrc.0 > /sys/kernel/config/usb_gadget/baseline/UDC
fi
: > /fake/modules
export MODLOAD_PROC=/fake/modules MODLOAD_DIR=$(ls -d /lib/modules/*/ | head -n 1)
log() { echo "$*" >> /run/stub.calls; }
mk() { rm -f "$1"; printf '#!/bin/sh\n%s\n' "$2" > "$1"; chmod +x "$1"; }
mk /usr/sbin/insmod 'echo "insmod $*" >> /run/stub.calls; n=${1##*/}; n=${n%%.ko*}; n=$(echo $n | tr - _); echo "$n 0 0 - Live 0x0" >> /fake/modules
case $n in sdhci_esdhc_imx) (sleep 1; mkdir -p /sys/class/net/wlan0/phy80211; echo phy0 > /sys/class/net/wlan0/phy80211/name; echo 02:11:22:aa:bb:cc > /sys/class/net/wlan0/address; echo 3 > /sys/class/net/wlan0/ifindex) & ;;
hci_uart) (sleep 2; mkdir -p /sys/class/bluetooth/hci0) & ;;
u2ac_ws2812) L=/sys/class/leds/rgb:status; mkdir -p $L; for f in color trigger brightness delay_on delay_off; do : > $L/$f; done ;; esac'
mk /usr/sbin/rmmod 'echo "rmmod $*" >> /run/stub.calls; grep -v "^$1 " /fake/modules > /fake/modules.n; mv /fake/modules.n /fake/modules'
mk /usr/sbin/iw 'echo "iw $*" >> /run/stub.calls; case "$*" in *channels*) printf "* 5180 MHz [36]\n\t  Maximum TX power: 20.0 dBm\n\t  Channel widths: 20MHz HT40+ VHT80\n";;
*"station dump"*) printf "Station 02:aa:bb:cc:dd:01 (on wlan0)\n\tinactive time:\t120 ms\n\trx bytes:\t1000\n\ttx bytes:\t2000\n\ttx retries:\t3\n\ttx failed:\t0\n\tsignal:  \t-45 dBm\n\tsignal avg:\t-46 dBm\n\ttx bitrate:\t300.0 MBit/s VHT-MCS 7\n\trx bitrate:\t270.0 MBit/s\n\tconnected time:\t60 seconds\n";;
*" info") printf "Interface wlan0\n\tssid AutoKit\n\ttype AP\n\tchannel 36 (5180 MHz), width: 40 MHz, center1: 5190 MHz\n\ttxpower 14.00 dBm\n";;
*scan*) [ -e /run/home-here ] && printf "BSS 0a:0b:0c:0d:0e:02(on wlan0)\n\tfreq: 2437.0\n\tsignal: -60.00 dBm\n\tSSID: Home Net\n";; esac; exit 0'
# btmgmt 5.87 on the unit: with a non-FIFO stdin (/dev/null) it quits before the reply, printing nothing
mk /usr/sbin/btmgmt '[ -p /dev/stdin ] || { echo "btmgmt $* (stdin not a FIFO: no reply)" >> /run/stub.calls; exit 0; }
echo "btmgmt $*" >> /run/stub.calls; case "$*" in *info*) echo "hci0: Primary controller"; echo "	current settings: bondable ssp br/edr le";; esac'
mk /usr/sbin/hostapd 'echo "hostapd $*" >> /run/stub.calls; while [ $# -gt 1 ]; do case $1 in -P) P=$2; shift;; -f) F=$2; shift;; esac; shift; done; C=$1; grep -E "^(ssid|vht_oper_chwidth)=" $C >> /run/stub.calls; sleep 600 & echo $! > $P'
mk /usr/sbin/hostapd_cli 'echo "hostapd_cli $*" >> /run/stub.calls; [ -s /run/hostapd.pid ] && echo state=ENABLED'
mk /usr/sbin/udhcpd 'echo "udhcpd $*" >> /run/stub.calls'
mk /usr/sbin/httpd 'echo "httpd $*" >> /run/stub.calls; sleep 600 &'
mk /usr/sbin/dropbear 'echo "dropbear $*" >> /run/stub.calls'
mk /usr/sbin/persist 'echo "persist $*" >> /run/stub.calls'
for b in /sbin/devmem /usr/sbin/devmem /bin/devmem; do [ -e $b ] && rm -f $b; done
mk /sbin/devmem 'echo "devmem $*" >> /run/stub.calls; echo 0x0010'
mk /usr/sbin/ip 'case "$*" in "-4 addr show usb0") echo "    inet 192.168.50.2/24 scope global usb0";; *) echo "ip $*" >> /run/stub.calls;; esac; exit 0'
mk /usr/sbin/ping 'echo "ping $*" >> /run/stub.calls; [ -e /run/computer ]'
rm -f /usr/sbin/arping; mk /usr/sbin/arping 'echo "arping $*" >> /run/stub.calls; [ -e /run/computer ]'
[ "$SCEN" = computer ] && : > /run/computer
: > /run/udhcpd-ncm.pid
mk /usr/libexec/bluetooth/bluetoothd 'echo "bluetoothd $*" >> /run/stub.calls; sleep 1; echo "bluetoothd[9]: Bluetooth daemon 5.79"; echo "bluetoothd[9]: Bluetooth management interface 1.22 initialized"; sleep 600'
# the home upload's client side (u2ac-home): joined 0.3 s after wpa_supplicant starts, a DHCP lease at once
mk /usr/sbin/wpa_supplicant 'echo "wpa_supplicant $*" >> /run/stub.calls; (sleep 0.3; echo up > /sys/class/net/wlan0/operstate) &
exec sleep 600'
mk /sbin/udhcpc 'echo "udhcpc $*" >> /run/stub.calls; while [ $# -gt 0 ]; do case $1 in -s) S=$2; shift;; esac; shift; done
interface=wlan0 ip=192.168.77.20 mask=24 router=192.168.77.1 "$S" bound'
# the stand-in relay reports the settings it would read from its config.toml (u2ac-aa's aa_conf writes them)
mk /usr/bin/aa-proxy-rs 'c() { sed -n "s/^[[:space:]]*$1[[:space:]]*=[[:space:]]*\([^[:space:]]*\).*/\1/p" /run/aa-etc/config.toml | tr "\n" "+"; }
echo "aa-proxy-rs xfer=$(c usb_gadget_write_transfer_bytes) guard=$(c bt_hfp_guard) start=$(c usb_gadget_accessory_start_wait_secs) enable=$(c usb_gadget_enable_wait_secs) legacy=$(c legacy) mitm=$(c mitm) dpi=$(c dpi) cwd=$(pwd)" >> /run/stub.calls; sleep 600'
mkdir -p /run/aa-etc /run/data
# flight recorder: a fake 'rootfs' MTD (plain file, mtd.sh's MTD_SYS/MTD_DEV) = squashfs header with
# bytes_used 10326016 (the r3 image) + erased flash; FL_ERASE writes 0xff; the saver's clock runs 25x fast
export MTD_SYS=/fake/mtdsys MTD_DEV=/fake/mtddev U2AC_TICK=0.2 FL_ERASE=/fake/erase U2AC_WATCH_GAP=50 U2AC_SLEEP_S=50
mkdir -p $MTD_SYS/mtd3 $MTD_DEV; echo rootfs > $MTD_SYS/mtd3/name; echo 12976128 > $MTD_SYS/mtd3/size
echo 65536 > $MTD_SYS/mtd3/erasesize
tr '\000' '\377' < /dev/zero | head -c 12976128 > $MTD_DEV/mtd3
printf 'hsqs' | dd of=$MTD_DEV/mtd3 conv=notrunc 2> /dev/null
printf '\000\220\235\000\000\000\000\000' | dd of=$MTD_DEV/mtd3 bs=1 seek=40 conv=notrunc 2> /dev/null
printf '#!/bin/sh\ntr "\\000" "\\377" < /dev/zero | head -c $(($3 * 65536)) | dd of="$1" bs=65536 seek=$(($2 / 65536)) conv=notrunc 2> /dev/null\n' > /fake/erase
chmod +x /fake/erase
SQ0=$(head -c 11927552 $MTD_DEV/mtd3 | md5sum | cut -d' ' -f1)
# the boot-slot counter: two attempts that never came up, then this boot (slot 2, still 00ff before rcS marks it)
mkdir -p $MTD_SYS/mtd5; echo bootstate > $MTD_SYS/mtd5/name; echo 65536 > $MTD_SYS/mtd5/size; echo 65536 > $MTD_SYS/mtd5/erasesize
tr '\000' '\377' < /dev/zero | head -c 65536 > $MTD_DEV/mtd5
printf '\000\377\000\377\000\377' | dd of=$MTD_DEV/mtd5 bs=1 seek=4096 conv=notrunc 2> /dev/null; echo 2 > /run/bootslot
if [ "$SCEN" = carhome ]; then
    # set up, the home network in range, a Pushgateway stand-in (nc: busybox httpd has no DELETE) on 127.0.0.1,
    # and slot seq 7 (a drive with metrics) in the flight log, as fl_write lays it out
    printf 'SSID=Home Net\nPMK=%s\nURL=http://127.0.0.1:19091/pg\n' 0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef \
        > /run/persist/u2ac-home.conf
    : > /run/home-here; : > /run/pgw.log
    mk /fake/pgw.sh 'read -r m p v; n=0; cr=$(printf "\r")
while read -r l; do l=${l%"$cr"}; [ -z "$l" ] && break; case $l in [Cc]ontent-[Ll]ength:*) n=${l#*: };; esac; done
[ "$n" -gt 0 ] && head -c "$n" > /dev/null; echo "$m ${p#/pg} $n" >> /run/pgw.log; printf "HTTP/1.0 200 OK\r\nDate: Sat, 28 Nov 2026 15:00:00 GMT\r\n\r\n"'
    nc -lk -s 127.0.0.1 -p 19091 -e /fake/pgw.sh &
    # a config.toml saved by the web UI before the USB/guard settings existed (none of them in it) and the
    # USB chunk switch at 4096: aa_conf adds our values and sets the switch's
    mkdir -p /run/persist/aa-etc
    grep -vE '^[[:space:]]*(usb_gadget_(accessory_start_wait_secs|enable_wait_secs|write_transfer_bytes)|bt_hfp_guard)[[:space:]]*=' \
        /usr/share/u2ac/aa-proxy-rs.config.toml > /run/persist/aa-etc/config.toml
    echo 4096 > /run/persist/u2ac-ffs-chunk
    for k in hu_cert hu_key md_cert md_key; do echo "test $k" > /run/persist/aa-etc/$k.pem; done
    : > /run/persist/u2ac-mitm; echo 130 > /run/persist/u2ac-dpi
    if [ "${XSCEN:-}" = cert ]; then
        # XSCEN=cert: nothing to upload, but the car-side certificate check is due (no record yet): the window
        # opens for it alone. A stub u2ac-certfetch serves a newer leaf (fake PEMs, "#NA <notafter> <serial>")
        pem() { printf -- '-----BEGIN CERTIFICATE-----\n#NA %s %s\n-----END CERTIFICATE-----\n' "$1" "$2"; }
        pem 1804127344 AA01 > /run/persist/aa-etc/md_cert.pem; echo "old key" > /run/persist/aa-etc/md_key.pem
        mk /usr/sbin/u2ac-certfetch 'echo "u2ac-certfetch $1 ${2##*/}" >> /run/stub.calls
case $1 in
get) echo "date=1796100000"
     case $2 in */certificate.pem) printf -- "-----BEGIN CERTIFICATE-----\n#NA 1830000000 BB02\n-----END CERTIFICATE-----\n" > "$3" ;; *) echo "new key" > "$3" ;; esac
     echo "ok bytes=1" ;;
verify) f=$2; set -- $(sed -n "s/^#NA //p" "$f" | head -n 1); echo "ok notafter=$1 serial=$2" ;;
info) f=$2; set -- $(sed -n "s/^#NA //p" "$f" | head -n 1); [ -n "${1:-}" ] || exit 2; echo "notafter=$1 serial=$2 subject=O=CarService" ;;
esac'
    else
        # plain carhome tests the upload: a check just done (not due), so the window stays the 4 s one
        printf 'last=1796100000 res=ok after=1830000000 n=0\n' > /run/persist/u2ac-certcheck
        { echo "=== metrics"; printf '# HELP u2ac_up up\n# TYPE u2ac_up gauge\nu2ac_up 1\n# TYPE u2ac_aa_event_seconds gauge\nu2ac_aa_event_seconds{event="proxying"} 23.3\n'
          echo "=== usb:configured"; } | gzip -c > /tmp/g
        l="U2AC-FLIGHTLOG 1 seq=7 up=86 why=session+60s bytes=$(wc -c < /tmp/g)"
        { echo "$l"; head -c $((512 - ${#l} - 1)) /dev/zero; cat /tmp/g; } \
            | dd of=$MTD_DEV/mtd3 bs=512 seek=$(((11927552 + 7 * 131072) / 512)) conv=notrunc 2> /dev/null
    fi
fi
case ${XSCEN:-} in
    capture | capturenoarea)
        # XSCEN=capture: MITM on (stand-in keys) and the capture switch on at boot; the relay's saved service
        # discovery response and a packet log as aa-proxy-rs writes them are there when the session goes live
        mkdir -p /run/persist/aa-etc /run/data/aa-proxy-rs /run/log
        for k in hu_cert hu_key md_cert md_key; do echo "test $k" > /run/persist/aa-etc/$k.pem; done
        : > /run/persist/u2ac-mitm; echo 130 > /run/persist/u2ac-dpi; : > /run/persist/u2ac-capture
        echo '{"headUnitName":"SYNC3","services":[{"id":1}]}' > /run/data/aa-proxy-rs/last-service-discovery-response.json
        E=$(printf '\033')
        { echo "1970-01-01, 00:00:30.100 ${E}[34m[INFO]${E}[0m message_id = 0006, Some(MESSAGE_SERVICE_DISCOVERY_RESPONSE), channel=0x00, service_kind=control"
          echo "1970-01-01, 00:00:30.101 ${E}[34m[INFO]${E}[0m "; printf 'proto {\n  make: "Ford"\n}\n'
          echo "1970-01-01, 00:00:31.000 ${E}[34m[INFO]${E}[0m message_id = 8001, Some(INPUT_MESSAGE_INPUT_REPORT), channel=0x05, service_kind=input_source"
          echo "1970-01-01, 00:00:31.001 ${E}[34m[INFO]${E}[0m "; printf 'proto {\n  key_event {\n    keys {\n      keycode: 87\n    }\n  }\n}\n'
          # the trip log (MITM on): the car at 40 m/s for 5 s = 200 m
          for sec in 32 33 34 35 36 37; do
              echo "1970-01-01, 00:00:$sec.000 ${E}[34m[INFO]${E}[0m message_id = 8003, Some(SENSOR_MESSAGE_BATCH), channel=0x01, service_kind=sensor_source"
              echo "1970-01-01, 00:00:$sec.001 ${E}[34m[INFO]${E}[0m "; printf 'proto {\n  speed_data {\n    speed_e3: 40000\n  }\n}\n'
          done
        } > /run/log/aa-proxy-rs.log ;;
    paused | unpaused)
        # MITM on with the four keys (stand-ins) and screen density 130, paused by mitm_check: for the installed
        # car-side cert (paused: passthrough) or for another one (unpaused: the cert changed, the pause is lifted)
        mkdir -p /run/persist/aa-etc
        for k in hu_cert hu_key md_cert md_key; do echo "test $k" > /run/persist/aa-etc/$k.pem; done
        : > /run/persist/u2ac-mitm; echo 130 > /run/persist/u2ac-dpi
        if [ "$XSCEN" = paused ]; then md5sum < /run/persist/aa-etc/md_cert.pem | cut -c1-16 > /run/persist/u2ac-mitm-paused
        else echo DEADBEEF00000000 > /run/persist/u2ac-mitm-paused; fi ;;
esac
# a save BEFORE state_restore (the radios failed at boot, then `u2ac-aa persist` / `dev on` by hand) must keep
# the archived pairing, not mirror the (absent) live dirs over it
u2ac-aa persist > /dev/null 2>&1
[ -s /run/persist/bluetooth/38:BA:B0:AA:BB:CC/11:22:33:44:55:66/info ] && echo "--- pre-restore save keeps pairings: yes" \
    || echo "--- pre-restore save keeps pairings: NO"
T0=$(cut -d. -f1 /proc/uptime)
timeout 60 u2ac-aa start; echo "start rc=$?"
# two phone upload runs this boot (u2ac-home presult letters): the drive records carry them (ph=)
mkdir -p /run/u2ac-home/phone; printf 'bw' > /run/u2ac-home/phone/codes
sleep 1
echo "--- u2ac-aa.log"; cat /run/log/u2ac-aa.log
echo "--- stub calls"; cat /run/stub.calls
echo "--- governor: $(cat /sys/devices/system/cpu/cpu0/cpufreq/scaling_governor) up_threshold=$(cat /sys/devices/system/cpu/cpufreq/ondemand/up_threshold)"
echo "--- fw path: $(cat /sys/module/firmware_class/parameters/path 2>/dev/null)"
echo "--- procs:"; ps | grep -E "aa-proxy|bluetoothd|dbus|hostapd|sleep 30" | grep -v grep
# saver: writes flash only when /run/persist really changed
c0=$(grep -c "^persist save" /run/stub.calls)
u2ac-aa persist; u2ac-aa persist
c1=$(grep -c "^persist save" /run/stub.calls)
mkdir -p /run/varlib/bluetooth/38:BA:B0:AA:BB:CC/AA:BB:CC:DD:EE:01; echo "[LinkKey]" > /run/varlib/bluetooth/38:BA:B0:AA:BB:CC/AA:BB:CC:DD:EE:01/info
u2ac-aa persist; u2ac-aa persist
c2=$(grep -c "^persist save" /run/stub.calls)
mkdir -p /run/varlib/bluetooth/38:BA:B0:AA:BB:CC/cache/AA:BB:CC:DD:EE:01; echo x > /run/varlib/bluetooth/38:BA:B0:AA:BB:CC/cache/AA:BB:CC:DD:EE:01/x
u2ac-aa persist
c3=$(grep -c "^persist save" /run/stub.calls)
echo "--- saver writes: idle=$((c1 - c0)) pairing=$((c2 - c1)) cache-only=$((c3 - c2))"
# log cap: a 2 MB log with an appending writer shrinks to the newest 256 KiB, the writer keeps appending
sed -n '/^cap_logs() {/,/^}/p' /usr/sbin/u2ac-aa > /tmp/cap.sh; . /tmp/cap.sh
head -c 2000000 /dev/zero | tr '\000' 'x' > /run/log/big.log; echo >> /run/log/big.log
exec 7>> /run/log/big.log; cap_logs; echo TAIL >&7; exec 7>&-
sz=$(wc -c < /run/log/big.log); last=$(tail -n 1 /run/log/big.log)
[ "$sz" -le 262200 ] && [ "$last" = TAIL ] && echo "--- cap_logs ok ($sz B)" || echo "--- cap_logs BAD ($sz B, last=$last)"
echo "--- state2=$(cat /sys/devices/system/cpu/cpu0/cpuidle/state2/disable)"
echo "--- known_devices: $(tr '\n' ' ' < /run/aa-etc/known_devices 2> /dev/null)"
case ${XSCEN:-} in paused | unpaused) echo "--- mitm paused flag: $(cat /run/persist/u2ac-mitm-paused 2> /dev/null || echo none)" ;; esac
# flight recorder (car mode: aa-proxy-rs is ours): the 90 s trigger = tick 18 = ~4 s here
# (waits for the slot, max 15 s: the fixed 5 s raced the slower emulated start once)
case $SCEN in car | carncm) n=0; until [ -n "$(u2ac-aa flightlog 2> /dev/null | head -n 1)" ] || [ $n -ge 30 ]; do sleep 0.5; n=$((n + 1)); done ;; esac
echo "--- flightlog list: $(u2ac-aa flightlog 2>&1 | head -n 1)"
echo "--- flightlog last: $(u2ac-aa flightlog last 2>&1 | grep -c '^=== ')"
# drive records (dr_rec) in the second half of the boot's first slot: one per 12 ticks after the slot (car modes)
case $SCEN in car | carncm | carhome)
    n=0; until [ "$(u2ac-aa flightlog last 2> /dev/null | grep -c '^D1 ')" -ge 2 ] || [ $n -ge 40 ]; do sleep 0.5; n=$((n + 1)); done ;; esac
echo "--- drive records: $(u2ac-aa flightlog last 2> /dev/null | grep -c '^D1 ') last=[$(u2ac-aa flightlog last 2> /dev/null | grep '^D1 ' | tail -n 1)]"
echo "--- reset: $(cat /run/u2ac-reset 2> /dev/null) bootfails=$(cat /run/u2ac-bootfails 2> /dev/null)"
echo "--- bt hidden: $(grep -h '^Discoverable=' /run/varlib/bluetooth/*/settings 2> /dev/null) advertise=$(sed -n 's/^[[:space:]]*advertise[[:space:]]*=[[:space:]]*\([a-z]*\).*/\1/p' /run/aa-etc/config.toml)"
if [ "$SCEN" = carhome ]; then
    # sent at boot before the hotspot came up; the slot this boot writes (seq 8, 90 s in) carries the mark home=7
    n=0; until u2ac-aa flightlog 2> /dev/null | grep -q ' seq=8 ' || [ $n -ge 30 ]; do sleep 0.5; n=$((n + 1)); done
    echo "--- home log: $(grep 'home upload:' /run/log/u2ac-aa.log | head -n 1 | sed 's/.*home upload: //')"
    echo "--- home order: $(awk '/home upload: sent/ { h = NR } /AP up/ { a = NR } END { print (h && a && h < a) ? "before-ap" : "WRONG" }' /run/log/u2ac-aa.log) $(awk '/^wpa_supplicant/ && !w { w = NR } /^hostapd -B/ && !hb { hb = NR } END { print (w && hb && w < hb) ? "wpa-then-hostapd" : "WRONG" }' /run/stub.calls)"
    echo "--- home server: $(tr '\n' ';' < /run/pgw.log)"
    echo "--- home mark: $(u2ac-aa flightlog 2> /dev/null | grep -o 'seq=8 .*')"
    if [ "${XSCEN:-}" = cert ]; then
        echo "--- cert: $(grep 'cert check:' /run/log/u2ac-aa.log | head -n 1 | sed 's/.*cert check: //')"
        echo "--- cert installed: $(sed -n 's/^#NA //p' /run/aa-etc/md_cert.pem) prev=$(sed -n 's/^#NA //p' /run/aa-etc/md_cert.prev.pem 2> /dev/null)"
        echo "--- cert order: $(awk '/cert check: installed/ { c = NR } /AP up/ { a = NR } END { print (c && a && c < a) ? "before-ap" : "WRONG" }' /run/log/u2ac-aa.log)"
        echo "--- cert saved: $(awk '/^u2ac-certfetch verify/ { v = NR } /^persist save/ && v && NR > v { print "yes"; f = 1; exit } END { if (!f) print "no" }' /run/stub.calls)"
    fi
fi
[ "$(head -c 11927552 $MTD_DEV/mtd3 | md5sum | cut -d' ' -f1)" = "$SQ0" ] && echo "--- squashfs region intact" \
    || echo "--- squashfs region CHANGED"
# the guard: a squashfs that reaches into the area -> no flight log at all
printf '\000\000\300\000' | dd of=$MTD_DEV/mtd3 bs=1 seek=40 conv=notrunc 2> /dev/null
echo "--- flightlog guard: $(u2ac-aa flightlog 2>&1 | head -n 1)"
# the capture drive below gets the area back; capturenoarea keeps it unusable (nothing saved, the switch stays on)
[ "${XSCEN:-}" = capture ] && printf '\000\220\235\000' | dd of=$MTD_DEV/mtd3 bs=1 seek=40 conv=notrunc 2> /dev/null
L=/sys/class/leds/rgb:status; echo "--- led: color=$(cat $L/color 2>/dev/null) trigger=$(cat $L/trigger 2>/dev/null)"
echo "--- ncm udc: [$(cat /sys/kernel/config/usb_gadget/baseline/UDC 2> /dev/null || echo none)] usbhost=$(cat /run/u2ac-usbhost)"
# radio watch: hostapd and bluetoothd die, then brcmfmac re-creates wlan0 (new index): the saver loop brings
# the AP and BlueZ back, and restarts aa-proxy-rs (when it runs) for the new bluetoothd
cnt() { grep -c "$1" /run/stub.calls; }
nh0=$(cnt '^hostapd -B'); nb0=$(cnt '^bluetoothd '); na0=$(cnt '^aa-proxy-rs xfer=')
kill "$(cat /run/hostapd.pid)" "$(cat /run/bluetoothd.pid)"
sleep 5
nh1=$(cnt '^hostapd -B'); nb1=$(cnt '^bluetoothd '); na1=$(cnt '^aa-proxy-rs xfer=')
echo 7 > /sys/class/net/wlan0/ifindex
sleep 2
nh2=$(cnt '^hostapd -B')
echo "--- watch: hostapd=$((nh1 - nh0)) bluetoothd=$((nb1 - nb0)) aa=$((na1 - na0)) recreate=$((nh2 - nh1)) ix=$(cat /run/u2ac-watch/wlan0.ix)"
grep 'watch:' /run/log/u2ac-aa.log
# health exporter: valid Prometheus text, each family in one block, no MAC address anywhere
u2ac-metrics > /tmp/metrics.txt 2> /tmp/metrics.err
sh /o/metricscheck.sh /tmp/metrics.txt
grep -E '^u2ac_(boot_phase_seconds\{phase="bt"\}|process_up\{name="bluetoothd"\}|wifi_station_signal_dbm|wifi_channel |radio_repairs_total\{what="hostapd"\}|aa_proxy_rss_bytes)' /tmp/metrics.txt | sed 's/^/metric: /'
# zstd-packed aa-proxy-rs (board.env ZSTD_PACK): start's zbin_unpack, the image's own u2ac-unzstd
echo "--- zbin: $(md5sum /run/zbin/aa-proxy-rs 2> /dev/null | cut -c1-32) done=$([ -e /run/zbin/.done ] && echo yes || echo no) link=$(readlink /usr/lib/zbin/../../bin/aa-proxy-rs 2> /dev/null)"
echo "--- status:"; u2ac-aa status
echo "--- persisted:"; ls -la /run/persist
# car-off sleep (u2ac-aa car_sleep): a live AA session (a real TCP session on 5288 + the accessory gadget
# configured), then the car stops using the port: after SLEEP_S the dongle sleeps in car mode (aa-proxy-rs
# runs), never in maintenance/dev. U2AC_SLEEP_S=50 = 10 ticks = 2 s on the selftest clock.
mkdir -p /sys/class/udc/ci_hdrc.0 /sys/kernel/config/usb_gadget/aatest; echo 0x2d00 > /sys/kernel/config/usb_gadget/aatest/idProduct
echo ci_hdrc.0 > /sys/kernel/config/usb_gadget/aatest/UDC; echo configured > /sys/class/udc/ci_hdrc.0/state
(sleep 600 | nc -l -p 5288 > /dev/null 2>&1) & ncl=$!   # stdin kept open: a background nc reads EOF and closes
# the listener up (slow under emulation), then a client: ESTABLISHED on :14A8 (tcp or tcp6, as in_session reads it)
est() { cat /proc/net/tcp /proc/net/tcp6 2> /dev/null | grep -c ':14A8 [0-9A-F:]* 01 '; }
n=0; until [ "$(est)" -gt 0 ] || [ $n -ge 20 ]; do (sleep 600 | nc 127.0.0.1 5288) > /dev/null 2>&1 & ncc=$!; sleep 1; n=$((n + 1)); done
echo "--- sleep session seen: $(est)"
bt0=$(grep -c '^btmgmt -i hci0 power off' /run/stub.calls)
# live = the light goes green (car_live); max 30 s
L=/sys/class/leds/rgb:status; n=0; until [ "$(cat $L/color 2> /dev/null)" = 003b00 ] || [ $n -ge 60 ]; do sleep 0.5; n=$((n + 1)); done
echo "--- sleep live light: $(cat $L/color 2> /dev/null)"
if [ "$SCEN" = car ] && [ -z "${XSCEN:-}" ]; then
    # the phone upload schedule (saver loop): a peer set up, no phone link possible here (no bnep, no radio):
    # the first run 36 ticks into the live session, a failed one again 12 ticks after, twice, then the 10 min
    # pace (120 ticks): exactly 3 runs, none more for a while
    printf 'URL=http://127.0.0.1:19093\n' > /run/persist/u2ac-home.conf
    printf '[Interface]\nPrivateKey = aGVsbG8gdGhpcyBpcyBhIHRlc3Qga2V5IG5vdCByZWFsIQ=\nAddress = 10.8.0.7/24\n[Peer]\nPublicKey = aGVsbG8gdGhpcyBpcyBhIHRlc3Qga2V5IG5vdCByZWFsIQ=\nEndpoint = vpn.example.org:51820\n' > /run/persist/u2ac-wg.conf
    : > /run/u2ac-home/phone/codes
    n=0; until [ "$(wc -c < /run/u2ac-home/phone/codes)" -ge 3 ] || [ $n -ge 240 ]; do sleep 0.5; n=$((n + 1)); done
    r3=$(cat /run/u2ac-home/phone/codes); sleep 6; r4=$(cat /run/u2ac-home/phone/codes)
    echo "--- phone schedule: runs=${#r3} later=${#r4} letters=$r4 pushed=$(echo "$r4" | tr -cd 'pl' | wc -c)"
    grep 'phone upload:' /run/log/u2ac-aa.log | head -4
    rm -f /run/persist/u2ac-home.conf /run/persist/u2ac-wg.conf
fi
if [ "${XSCEN:-}" = capture ] || [ "${XSCEN:-}" = capturenoarea ]; then
    # the capture slot 120 s (24 ticks) into the live session, then the switch off and the slot recorded
    n=0; until grep -qE 'capture: (saved|nothing saved)' /run/log/u2ac-aa.log || [ $n -ge 40 ]; do sleep 0.5; n=$((n + 1)); done
    sleep 1
    echo "--- capture slot: $(u2ac-aa flightlog 2> /dev/null | grep -o 'seq=[0-9]* up=[0-9]* why=capture')"
    u2ac-aa capture show > /tmp/cap.txt 2>&1
    echo "--- capture show: sdr=$(grep -c '"headUnitName":"SYNC3"' /tmp/cap.txt) make=$(grep -c '^  make: "Ford"' /tmp/cap.txt) key=$(grep -c 'keycode: 87' /tmp/cap.txt)"
    echo "--- capture after: switch=$([ -e /run/persist/u2ac-capture ] && echo on || echo off) done=$(cut -d' ' -f1 /run/persist/u2ac-capture-done 2> /dev/null) marker=$([ -e /run/u2ac-capture-on ] && echo yes || echo no) saved=$(grep -c '^persist save' /run/stub.calls)"
    grep 'capture:' /run/log/u2ac-aa.log
    # the trip (relay_tick) on the drive record and in the exporter
    # (drive records live in the boot's first slot, the capture slot is a later one)
    echo "--- trip D1: $(for q in $(u2ac-aa flightlog 2> /dev/null | sed -n 's/.* seq=\([0-9]*\) .*/\1/p'); do u2ac-aa flightlog "$q"; done 2> /dev/null | grep '^D1 ' | tail -n 1 | grep -o 'km=[^ ]* vmx=[^ ]*')"
    echo "--- trip metrics: $(u2ac-metrics 2> /dev/null | grep -E '^u2ac_trip_(speed_max_kmh|car_sensor\{sensor="speed"\})' | tr '\n' ' ')"
fi
kill $ncl $ncc 2> /dev/null; pkill -x nc 2> /dev/null
echo suspended > /sys/class/udc/ci_hdrc.0/state
n=0; until [ -e /run/u2ac-sleeping ] || [ $n -ge 40 ]; do sleep 0.5; n=$((n + 1)); done; sleep 1
echo "--- sleep: sleeping=$([ -e /run/u2ac-sleeping ] && echo yes || echo no) aa=$(pgrep -x aa-proxy-rs > /dev/null && echo running || echo stopped) bt_off=$(( $(grep -c '^btmgmt -i hci0 power off' /run/stub.calls) - bt0 )) udc=[$(cat /sys/kernel/config/usb_gadget/aatest/UDC)] led=$(cat /sys/class/leds/rgb:status/color 2> /dev/null) wake=$([ -s /run/u2ac-wake.pid ] && kill -0 "$(cat /run/u2ac-wake.pid)" 2> /dev/null && echo waiting || echo none)"
grep 'sleep:' /run/log/u2ac-aa.log | head -3
u2ac-aa status | grep 'car-off sleep'
u2ac-metrics | grep '^u2ac_sleep'
