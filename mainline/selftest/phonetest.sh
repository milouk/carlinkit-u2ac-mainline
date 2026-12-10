#!/bin/sh
# Phone upload (u2ac-home phone) in the image: fake flight-log slots on a fake rootfs MTD, stubbed u2ac-pan / wg /
# udhcpc / ip / btmgmt, the real busybox wget and nc (an nc Pushgateway stand-in). Run by run.sh.
set -u
pass=0; failn=0
chk() { if [ "$2" = "$3" ]; then pass=$((pass + 1)); else failn=$((failn + 1)); echo "FAIL $1: got '$2' want '$3'"; fi; }
has() { if grep -q -e "$2" "$3" 2> /dev/null; then pass=$((pass + 1)); else failn=$((failn + 1)); echo "FAIL $1: no '$2' in $3"; fi; }
hasnt() { if grep -q -e "$2" "$3" 2> /dev/null; then failn=$((failn + 1)); echo "FAIL $1: '$2' in $3"; else pass=$((pass + 1)); fi; }
mk() { rm -f "$1"; printf '#!/bin/sh\n%s\n' "$2" > "$1"; chmod +x "$1"; }

mkdir -p /run/persist /run/log /run/aa-etc /fake/net/wlan0
: > /run/log/u2ac-aa.log; : > /run/calls
export U2AC_HOME_SYS=/fake/net U2AC_HOME_KEEP=30 U2AC_PAN=/fake/u2ac-pan U2AC_WG=/fake/wg U2AC_MODLOAD=true U2AC_WG_HS_TICKS=5
# the test server's 127.0.0.1 counts as a home-network address: every run asks the health check first (the phone
# on the home network = /run/pgw.lan, else the stand-in answers 404 there, as a mobile network would not answer)
export U2AC_LAN_TEST='127.*'
# fake rootfs MTD as in hometest.sh: squashfs header + erased flash, the flight-log area is the last 1 MiB
export MTD_SYS=/fake/mtdsys MTD_DEV=/fake/mtddev
mkdir -p $MTD_SYS/mtd3 $MTD_DEV; echo rootfs > $MTD_SYS/mtd3/name; echo 12976128 > $MTD_SYS/mtd3/size
echo 65536 > $MTD_SYS/mtd3/erasesize
tr '\000' '\377' < /dev/zero | head -c 12976128 > $MTD_DEV/mtd3
printf 'hsqs' | dd of=$MTD_DEV/mtd3 conv=notrunc 2> /dev/null
printf '\000\220\235\000\000\000\000\000' | dd of=$MTD_DEV/mtd3 bs=1 seek=40 conv=notrunc 2> /dev/null
FLOFF=$((12976128 - 1048576))
# slot SEQ: a slot with metrics as fl_write lays it out; /tmp/recs (lines) = its drive records
slot() {
    { echo "=== u2ac flight log: up 88.00 s"; echo "=== metrics"
      printf '# HELP u2ac_up 1 while the exporter answers\n# TYPE u2ac_up gauge\nu2ac_up 1\n'
      echo "=== tcp"; } | gzip -c > /tmp/g
    _l="U2AC-FLIGHTLOG 1 seq=$1 up=88 why=session+60s bytes=$(wc -c < /tmp/g)"
    { echo "$_l"; head -c $((512 - ${#_l} - 1)) /dev/zero; cat /tmp/g; } > /tmp/slot
    dd if=/tmp/slot of=$MTD_DEV/mtd3 bs=512 seek=$(((FLOFF + ($1 % 8) * 131072) / 512)) conv=notrunc 2> /dev/null
    _r=0; [ -s /tmp/recs ] && while read -r _x; do printf '%-255.255s\n' "$_x" \
        | dd of=$MTD_DEV/mtd3 bs=256 seek=$(((FLOFF + ($1 % 8) * 131072 + 65536) / 256 + _r)) conv=notrunc 2> /dev/null; _r=$((_r + 1)); done < /tmp/recs
    rm -f /tmp/recs
}
slot 2; slot 3
echo 'D1 up=300 t=x ls=250 ses=1 err=0 ring=0 rst=0 rep=0 tmax=40 bmin=108 sta=1 dev=1 join=1 txf=0 rx=1 tx=1 mem=88000 cpu=10 km=3.0 vmx=50 mv=200 id=20 st=2 hb=0 ha=0 nt=0 sn=47' > /tmp/recs
slot 4
echo 4 > /run/u2ac-fl.first   # slot 4 = this boot's

# stubs. u2ac-pan: the link up as bnep0 (rc from /run/pan.rc; /run/pan.drop = the phone ends it at once, as
# Android does with its tethering switch off), down removes it
mk /fake/u2ac-pan 'echo "pan $*" >> /run/calls
case $1 in
  up) rc=$(cat /run/pan.rc 2> /dev/null || echo 0); [ "$rc" = 0 ] || { echo "u2ac-pan: connect $2: Connection refused" >&2; exit "$rc"; }
      [ -e /run/pan.drop ] || mkdir -p /fake/net/bnep0; echo bnep0 ;;
  down) rm -rf /fake/net/bnep0 ;;
esac; exit 0'
# wg: setconf keeps what it was given; show = the handshake time (0 = none yet, with /run/wg.nohs)
mk /fake/wg 'echo "wg $*" >> /run/calls
case $1 in
  setconf) cp "$3" /run/wg.seen; [ -e /run/wg.fail ] && { echo "Name or service not known: vpn.example.org:51820" >&2; exit 1; } ;;
  show) if [ -e /run/wg.nohs ]; then printf "KEY\t0\n"; else printf "KEY\t1795878000\n"; fi ;;
esac; exit 0'
mk /sbin/udhcpc 'echo "udhcpc $*" >> /run/calls; while [ $# -gt 0 ]; do case $1 in -s) S=$2;; -i) I=$2;; esac; shift; done
[ -e /fake/net/bnep0 ] && [ ! -e /run/pan.nodhcp ] || exit 1
interface=$I ip=192.168.44.7 mask=24 router=192.168.44.1 dns=192.168.44.1 "$S" bound'
mk /usr/sbin/ip 'echo "ip $*" >> /run/calls; exit 0'
for b in /sbin/ip /bin/ip /usr/bin/ip; do [ -e $b ] && ln -sf /usr/sbin/ip $b; done
mk /usr/bin/btmgmt 'echo "btmgmt $*" >> /run/calls; case "$*" in *con*) echo "C0:1C:6A:11:22:33 type BR/EDR";; esac'
printf 'aa:bb:cc:00:00:01\nc0:1c:6a:11:22:33\n' > /run/aa-etc/known_devices
# the Pushgateway stand-in (as in hometest.sh)
mk /fake/pgw.sh 'read -r m p v; n=0; cr=$(printf "\r")
while read -r l; do l=${l%"$cr"}; [ -z "$l" ] && break; case $l in [Cc]ontent-[Ll]ength:*) n=${l#*: };; esac; done
b=; [ "$n" -gt 0 ] && b=$(head -c "$n")
p=${p#/pg}
if [ "$p" = /-/healthy ]; then echo "$m $p" >> /run/pgw.hl
  if [ -e /run/pgw.lan ]; then printf "HTTP/1.0 200 OK\r\nContent-Type: text/plain\r\n\r\nOK\n"
  else printf "HTTP/1.0 404 Not Found\r\nContent-Type: text/plain\r\n\r\nno\n"; fi; exit 0; fi
echo "$m $p $n" >> /run/pgw.log
if [ -e /run/pgw.fail ]; then printf "HTTP/1.0 500 Internal Server Error\r\nContent-Type: text/plain\r\n\r\nno\n"
else printf "HTTP/1.0 200 OK\r\nDate: Sat, 28 Nov 2026 15:00:00 GMT\r\nContent-Type: text/plain\r\n\r\n"; fi'
: > /run/pgw.log; : > /run/pgw.hl
nc -lk -s 127.0.0.1 -p 19092 -e /fake/pgw.sh &
sleep 1
state() { cut -d' ' -f1 /run/u2ac-home/phone/result 2> /dev/null; }
R() { cut -d' ' -f4- /run/u2ac-home/phone/result 2> /dev/null; }
printf 'URL=http://127.0.0.1:19092/pg\n' > /run/persist/u2ac-home.conf   # no home Wi-Fi: the phone needs only the server
KEY=aGVsbG8gdGhpcyBpcyBhIHRlc3Qga2V5IG5vdCByZWFsIQ=

# A. no peer: nothing tried
u2ac-home phoneon; chk "no peer: phoneon" $? 1
u2ac-home phone 20 > /dev/null; chk "no peer rc" $? 1
chk "no peer state" "$(state)" failed
has "no peer said" 'no WireGuard peer set up' /run/u2ac-home/phone/result
hasnt "no peer: no Bluetooth" '^pan ' /run/calls
u2ac-home status > /tmp/st; has "status no peer" '^phone upload: off (no WireGuard peer set up)$' /tmp/st

# B. a peer file without an endpoint: refused before any radio work
printf '[Interface]\nPrivateKey = %s\nAddress = 10.8.0.7/24\n[Peer]\nPublicKey = %s\n' "$KEY" "$KEY" > /run/persist/u2ac-wg.conf
u2ac-home phone 20 > /dev/null; chk "bad peer rc" $? 1
has "bad peer said" 'peer file is not usable' /run/u2ac-home/phone/result
hasnt "bad peer: no Bluetooth" '^pan ' /run/calls
chk "bad peer: no key left in RAM" "$(ls /run/u2ac-home/phone/wg.conf 2> /dev/null | wc -l)" 0

# C. the wg-easy client file (IPv6 address too, DNS, a full-tunnel AllowedIPs): 2 older slots + this boot's sent
cat > /run/persist/u2ac-wg.conf << EOF
[Interface]
PrivateKey = $KEY
Address = 10.8.0.7/24, fdcc:ad94:bacf:61a4::cafe:7/112
DNS = 10.1.0.5

[Peer]
PublicKey = $KEY
PresharedKey = $KEY
AllowedIPs = 0.0.0.0/0, ::/0
PersistentKeepalive = 0
Endpoint = vpn.example.org:51820
EOF
u2ac-home phoneon; chk "phoneon" $? 0
: > /run/calls
u2ac-home phone 20 > /dev/null; chk "send rc" $? 0
chk "send state" "$(state)" pushed
chk "order" "$(grep -o 'log_seq/[0-9]*' /run/pgw.log | tr '\n' ' ')" "log_seq/2 log_seq/3 log_seq/4 "
has "the connected phone" '^pan up C0:1C:6A:11:22:33 bnep0 ' /run/calls
chk "a leftover link cleared first" "$(grep '^pan ' /run/calls | head -n 1 | cut -d' ' -f1-3)" "pan down C0:1C:6A:11:22:33"
chk "a leftover wg0 removed first" "$(grep '^ip link' /run/calls | grep wg0 | head -n 1)" "ip link del wg0"
has "handshake asked before the upload" '^wg show wg0 latest-handshakes' /run/calls
has "dhcp on bnep0" '^udhcpc -i bnep0 ' /run/calls
has "wg interface" '^ip link add wg0 type wireguard' /run/calls
has "wg tunnel address /32" '^ip addr add 10.8.0.7/32 dev wg0' /run/calls
has "route to the server only" '^ip route add 127.0.0.1/32 dev wg0' /run/calls
has "wg setconf: key" "^PrivateKey = $KEY$" /run/wg.seen
has "wg setconf: psk" "^PresharedKey = $KEY$" /run/wg.seen
has "wg setconf: endpoint" '^Endpoint = vpn.example.org:51820$' /run/wg.seen
has "wg setconf: the server alone" '^AllowedIPs = 127.0.0.1/32$' /run/wg.seen
hasnt "wg setconf: no Address (wg-quick only)" '^Address' /run/wg.seen
hasnt "wg setconf: no DNS" '^DNS' /run/wg.seen
has "wg down after" '^ip link del wg0' /run/calls
has "Bluetooth down after" '^pan down C0:1C:6A:11:22:33' /run/calls
chk "mark: older slots only" "$(cat /run/u2ac-home/sent)" 3
chk "mark persist (RAM)" "$(cat /run/persist/u2ac-home.sent)" 3
chk "nothing left in RAM" "$(ls /run/u2ac-home/phone/wg.conf /run/u2ac-home/phone/ip /run/resolv.conf 2> /dev/null | wc -l)" 0
has "stats" '^prep=[0-9]* link=[0-9]* address=[0-9]* wireguard=[0-9]* tunnels=1 via=wireguard$' /run/u2ac-home/phone/stats
has "home network asked first" '^ip route add 127.0.0.1/32 via 192.168.44.1 dev bnep0$' /run/calls
has "home network: health check" '^GET /-/healthy$' /run/pgw.hl
has "home network: no answer, its route gone" '^ip route del 127.0.0.1/32 dev bnep0$' /run/calls
chk "home network asked before any tunnel" "$(grep -n -e '^ip route add 127.0.0.1/32 via' -e '^ip link add wg0' /run/calls | head -n 1 | cut -d' ' -f2)" "route"
has "result says WireGuard" 'through WireGuard (logs read ' /run/u2ac-home/phone/result
ck=$(( $(cat /run/u2ac-clock) + $(cut -d. -f1 /proc/uptime) - 1795878000 ))
[ $ck -ge -2 ] && [ $ck -le 30 ] && pass=$((pass + 1)) || { failn=$((failn + 1)); echo "FAIL clock offset off by $ck s"; }
u2ac-home status > /tmp/st; has "status on" '^phone upload: on (Bluetooth tethering, then the home network or WireGuard to 127.0.0.1:19092, during drives), this boot: sent 3 log' /tmp/st
has "status: the runs" ' (runs: xxp)$' /tmp/st
grep -q 'phone upload: sent 3 log(s) up to seq 4' /run/log/u2ac-aa.log && pass=$((pass + 1)) || { failn=$((failn + 1)); echo "FAIL log line"; }
echo "--- C: $(R)"

# D. 10 min later: only this boot's slot again (its drive records grew), the mark stays
: > /run/pgw.log; : > /run/calls
u2ac-home phone 20 > /dev/null; chk "again rc" $? 0
chk "again: this boot's slot only" "$(grep -o 'log_seq/[0-9]*' /run/pgw.log | tr '\n' ' ')" "log_seq/4 "
chk "again: mark" "$(cat /run/u2ac-home/sent)" 3

# E. the next boot: /run/persist lost the mark (a drive never saves it), slot 4's drive record carries hm=3;
# slot 5 is the new boot's. Slot 4 goes once more (final) and is marked, slot 5 is not
rm -f /run/persist/u2ac-home.sent /run/u2ac-home/sent
echo 'D1 up=600 t=x ls=550 ses=1 err=0 ring=0 rst=0 rep=0 tmax=41 bmin=108 sta=1 dev=1 join=1 txf=0 rx=1 tx=1 mem=88000 cpu=10 hm=3 km=6.0 vmx=60 mv=500 id=30 st=3 hb=0 ha=0 nt=0 sn=47' > /tmp/recs
slot 4; slot 5; echo 5 > /run/u2ac-fl.first
u2ac-home prep; chk "prep: mark from the drive record" "$(cat /run/u2ac-home/base)" 3
: > /run/pgw.log
u2ac-home phone 20 > /dev/null; chk "next boot rc" $? 0
chk "next boot: 4 final + 5" "$(grep -o 'log_seq/[0-9]*' /run/pgw.log | tr '\n' ' ')" "log_seq/4 log_seq/5 "
chk "next boot: mark 4" "$(cat /run/u2ac-home/sent)" 4

# F. the phone away / tethering service absent: no address work, no Bluetooth "down"
echo 3 > /run/pan.rc; slot 6; : > /run/calls
u2ac-home phone 20 > /dev/null; chk "away rc" $? 1
has "away said" 'phone away or Bluetooth tethering off' /run/u2ac-home/phone/result
hasnt "away: no dhcp" '^udhcpc' /run/calls
chk "away: nothing after the failed link" "$(grep -e '^pan ' -e '^udhcpc' -e '^wg ' /run/calls | tail -n 1 | cut -d' ' -f1-2)" "pan up"
hasnt "away: no wg" '^wg ' /run/calls
rm -f /run/pan.rc

# G. tethering switched off: Android takes the link and drops it -> no address, said so, the link ended
: > /run/pan.drop; : > /run/calls
u2ac-home phone 20 > /dev/null; chk "dropped rc" $? 1
has "dropped said" 'is Bluetooth tethering on' /run/u2ac-home/phone/result
has "dropped: down" '^pan down' /run/calls
hasnt "dropped: no wg" '^wg ' /run/calls
rm -f /run/pan.drop

# H. WireGuard cannot start (the endpoint name does not resolve): said, cleaned up
: > /run/wg.fail; : > /run/calls
u2ac-home phone 20 > /dev/null; chk "wg fail rc" $? 1
has "wg fail said" 'WireGuard did not start: Name or service not known' /run/u2ac-home/phone/result
has "wg fail: wg0 removed" '^ip link del wg0' /run/calls
has "wg fail: link down" '^pan down' /run/calls
chk "wg fail: no key left in RAM" "$(ls /run/u2ac-home/phone/wg.conf 2> /dev/null | wc -l)" 0
rm -f /run/wg.fail

# H2. no handshake (the server away, a lagging tunnel): a second new tunnel, then said, cleaned up
: > /run/wg.nohs; : > /run/calls; : > /run/pgw.log
u2ac-home phone 20 > /dev/null; chk "no handshake rc" $? 1
has "no handshake said" 'no WireGuard handshake with vpn.example.org:51820 (2 new tunnels' /run/u2ac-home/phone/result
chk "no handshake: two new tunnels" "$(grep -c '^ip link add wg0 type wireguard' /run/calls)" 2
chk "no handshake: nothing posted" "$(wc -l < /run/pgw.log)" 0
has "no handshake: wg0 removed" '^ip link del wg0' /run/calls
has "no handshake: link down" '^pan down' /run/calls
rm -f /run/wg.nohs

# I. the server answers 500: failed, mark kept
: > /run/pgw.fail; mk=$(cat /run/u2ac-home/sent)
u2ac-home phone 20 > /dev/null; chk "server fail rc" $? 1
chk "server fail state" "$(state)" failed
chk "server fail: mark kept" "$(cat /run/u2ac-home/sent)" "$mk"
rm -f /run/pgw.fail

# J. switched off; one run at a time
: > /run/persist/u2ac-phone-off
u2ac-home phoneon; chk "off: phoneon" $? 1
u2ac-home status > /tmp/st; has "status off" '^phone upload: off (switched off)$' /tmp/st
rm -f /run/persist/u2ac-phone-off
( exec 9> /run/u2ac-home/phone/lock; flock 9; sleep 3 ) & hold=$!; sleep 0.5
u2ac-home phone 20 > /dev/null 2>&1; chk "busy rc" $? 1
wait $hold

# K. the exporter carries the last run (a good one again first)
u2ac-home phone 20 > /dev/null; chk "good again rc" $? 0
u2ac-metrics > /tmp/m 2> /dev/null
has "metric enabled" '^u2ac_phone_upload_enabled 1$' /tmp/m
has "metric result" '^u2ac_phone_upload_result{result="pushed"} 1$' /tmp/m
has "metric phases" '^u2ac_phone_upload_phase_seconds{phase="wireguard"} ' /tmp/m
has "metric tunnels" '^u2ac_phone_upload_tunnels 1$' /tmp/m
has "metric route" '^u2ac_phone_upload_route{route="wireguard"} 1$' /tmp/m
has "metric prep phase" '^u2ac_phone_upload_phase_seconds{phase="prep"} ' /tmp/m
sh /o/metricscheck.sh /tmp/m > /tmp/mc; has "metrics valid" '^--- metrics: [1-9][0-9]* samples, 0 bad, 0 dup, 0 outside' /tmp/mc

# L. the phone on the home network (its Wi-Fi): straight to the server through the phone, no tunnel at all
: > /run/pgw.lan; : > /run/calls; : > /run/pgw.log
u2ac-home phone 20 > /dev/null; chk "home network rc" $? 0
chk "home network state" "$(state)" pushed
has "home network said" 'over the home network (logs read ' /run/u2ac-home/phone/result
has "home network: route via the phone" '^ip route add 127.0.0.1/32 via 192.168.44.1 dev bnep0$' /run/calls
hasnt "home network: no tunnel" '^ip link add wg0' /run/calls
hasnt "home network: no wg" '^wg ' /run/calls
chk "home network: this boot's slots sent" "$(grep -o 'log_seq/[0-9]*' /run/pgw.log | tr '\n' ' ')" "log_seq/5 log_seq/6 "
has "home network: route gone after" '^ip route del 127.0.0.1/32 dev bnep0$' /run/calls
has "home network: link down after" '^pan down C0:1C:6A:11:22:33' /run/calls
has "home network stats" ' tunnels=0 via=home_wifi$' /run/u2ac-home/phone/stats
chk "home network: no key left in RAM" "$(ls /run/u2ac-home/phone/wg.conf 2> /dev/null | wc -l)" 0
u2ac-metrics > /tmp/m 2> /dev/null; has "metric route home" '^u2ac_phone_upload_route{route="home_wifi"} 1$' /tmp/m
rm -f /run/pgw.lan

# M. every run's letter, in order: A, B no setup (x), C D E pushed (p), F away (b), G tethering off (o), H no
# WireGuard (g), H2 no handshake (w), I server (s), J off and busy (none), K pushed (p), L home network (l)
chk "run letters" "$(cat /run/u2ac-home/phone/codes)" xxpppbogwspl
# ... which dr_rec writes on the drive records (ph=) and the next upload sends as u2ac_drive_phone_runs
echo 'D1 up=900 t=x ls=850 ses=1 err=0 ring=0 rst=0 rep=0 tmax=41 bmin=108 sta=1 dev=1 join=1 txf=0 rx=1 tx=1 mem=88000 cpu=10 hm=4 ph=pbbw km=6.0 vmx=60 mv=500 id=30 st=3 hb=0 ha=0 nt=0 sn=47' > /tmp/recs
slot 7; u2ac-home prep
has "drive body: pushed runs" '^u2ac_drive_phone_runs{result="pushed"} 1$' /run/u2ac-home/q/7.prom
has "drive body: phone away runs" '^u2ac_drive_phone_runs{result="phone_away"} 2$' /run/u2ac-home/q/7.prom
has "drive body: no handshake runs" '^u2ac_drive_phone_runs{result="no_handshake"} 1$' /run/u2ac-home/q/7.prom
chk "drive body: one TYPE line" "$(grep -c '^# TYPE u2ac_drive_phone_runs gauge$' /run/u2ac-home/q/7.prom)" 1
hasnt "drive body: none for a record without ph" 'u2ac_drive_phone_runs' /run/u2ac-home/q/5.prom
echo "phone: pass=$pass fail=$failn"
