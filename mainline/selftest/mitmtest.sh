#!/bin/sh
# u2ac-aa mitm-check in the image: the car's verdict on our MITM car-side certificate, read from crafted relay
# logs (/run/log/aa-proxy-rs.log as aa-proxy-rs writes it, colour codes included), persist and killall stubbed.
# Run by run.sh.
set -u
pass=0; failn=0
chk() { if [ "$2" = "$3" ]; then pass=$((pass + 1)); else failn=$((failn + 1)); echo "FAIL $1: got '$2' want '$3'"; fi; }
has() { if grep -q -e "$2" "$3" 2> /dev/null; then pass=$((pass + 1)); else failn=$((failn + 1)); echo "FAIL $1: no '$2' in $3"; fi; }
hasnt() { if grep -q -e "$2" "$3" 2> /dev/null; then failn=$((failn + 1)); echo "FAIL $1: '$2' in $3"; else pass=$((pass + 1)); fi; }
mk() { rm -f "$1"; printf '#!/bin/sh\n%s\n' "$2" > "$1"; chmod +x "$1"; }
mkdir -p /run/persist /run/log /run/aa-etc
mk /usr/sbin/persist 'echo "persist $*" >> /run/stub.calls'
mk /usr/sbin/killall 'echo "killall $*" >> /run/stub.calls'
L=/run/log/aa-proxy-rs.log
E=$(printf '\033')
# ses CARTLS END SECONDS: one session as the relay logs it (the SYNC 3 run of 2026-11-30): proxying, the phone's
# TLS leg, the car's (CARTLS 1), the end (timeout = the car went silent, reset = the phone went away, none)
ses() {
    echo "1970-01-01, 00:00:25.946 ${E}[34m[INFO]${E}[0m ${E}[3m${E}[90m proxy: ${E}[0m ♾️ Starting to proxy data between HU and MD..."
    echo "1970-01-01, 00:00:26.089 ${E}[34m[INFO]${E}[0m ${E}[3m${E}[90m mitm/MD: ${E}[0m 🔒 stage #3: SSL handshake: SSL negotiation finished successfully (TLSv1_2)"
    [ "$1" = 1 ] && echo "1970-01-01, 00:00:26.146 ${E}[34m[INFO]${E}[0m ${E}[3m${E}[90m mitm/HU: ${E}[0m 🔒 stage #2: SSL handshake: SSL negotiation finished successfully (TLSv1_2)"
    case $2 in
        timeout) echo "1970-01-01, 00:00:41.153 ${E}[31m[ERROR]${E}[0m ${E}[3m${E}[90m proxy: ${E}[0m 🔴 Connection error: read_input_data: timeout" ;;
        reset) echo "1970-01-01, 00:00:41.153 ${E}[31m[ERROR]${E}[0m ${E}[3m${E}[90m proxy: ${E}[0m 🔴 Connection error: read_input_data: read error" ;;
    esac
    echo "1970-01-01, 00:00:41.159 ${E}[34m[INFO]${E}[0m ${E}[3m${E}[90m proxy: ${E}[0m ⌛ session time: $3"
}
# a boot with MITM on (aa_conf's marker), the car-side pair "B" installed
fresh() {
    rm -f /run/u2ac-mitm.* /run/persist/u2ac-mitm-paused /run/persist/u2ac-cert-fresh /run/persist/u2ac-cert-rejected \
        /run/aa-etc/md_cert.prev.pem /run/aa-etc/md_key.prev.pem /run/persist.sig
    printf '[proxy]\n  mitm = true\n  dpi = 130\n' > /run/aa-etc/config.toml
    echo "cert B" > /run/aa-etc/md_cert.pem; echo "key B" > /run/aa-etc/md_key.pem
    : > $L; : > /run/stub.calls; : > /run/log/u2ac-aa.log; : > /run/u2ac-mitm-on
}
ID() { md5sum < "$1" | cut -c1-16; }   # cert_id's fallback: these files are not certificates
n() { ls "$@" 2> /dev/null | wc -l; }

# A. silent twice after the car-side handshake, no newly fetched cert to go back from: MITM paused for this cert
fresh
ses 1 timeout "15s 212ms 901us 710ns" >> $L
u2ac-aa mitm-check
chk "A: one is not enough" "$(cat /run/u2ac-mitm.rej) $(n /run/persist/u2ac-mitm-paused)" "1 0"
hasnt "A: no restart yet" 'killall' /run/stub.calls
ses 1 timeout "14s 900ms 1us 5ns" >> $L
u2ac-aa mitm-check
chk "A: paused for this cert" "$(cat /run/persist/u2ac-mitm-paused 2> /dev/null)" "$(ID /run/aa-etc/md_cert.pem)"
has "A: relay config to passthrough" '^  mitm = false$' /run/aa-etc/config.toml
chk "A: no more checks" "$(n /run/u2ac-mitm-on)" 0
has "A: to flash" '^persist save' /run/stub.calls
has "A: relay restarted" '^killall aa-proxy-rs' /run/stub.calls
has "A: said" 'MITM paused: the car rejected the certificate' /run/log/u2ac-aa.log
has "A: each one logged" 'the car went silent 14 s after the TLS handshake (2 in a row)' /run/log/u2ac-aa.log

# B. the same with a cert the home window just fetched: the previous pair back, that serial never taken again
fresh
echo "cert A" > /run/aa-etc/md_cert.prev.pem; echo "key A" > /run/aa-etc/md_key.prev.pem
echo "XYZ 1796100000" > /run/persist/u2ac-cert-fresh
NEW=$(ID /run/aa-etc/md_cert.pem)
ses 1 timeout "15s 1ms" >> $L; ses 1 timeout "16s 2ms" >> $L
u2ac-aa mitm-check
chk "B: previous pair back" "$(cat /run/aa-etc/md_cert.pem) / $(cat /run/aa-etc/md_key.pem)" "cert A / key A"
chk "B: rejected serial noted" "$(cat /run/persist/u2ac-cert-rejected 2> /dev/null)" "$NEW"
chk "B: MITM stays on, not paused" "$(grep -c '^  mitm = true$' /run/aa-etc/config.toml) $(n /run/persist/u2ac-mitm-paused)" "1 0"
chk "B: fresh mark gone" "$(n /run/persist/u2ac-cert-fresh)" 0
chk "B: checks go on (the old cert next)" "$(n /run/u2ac-mitm-on)" 1
has "B: relay restarted" '^killall aa-proxy-rs' /run/stub.calls
has "B: said" 'back to the previous one' /run/log/u2ac-aa.log

# C. one silent session, one the phone ended, then one that lasts: accepted, nothing changed, checks stop
fresh
echo "XYZ 1796100000" > /run/persist/u2ac-cert-fresh
ses 1 timeout "15s" >> $L; ses 1 reset "10s 5ms" >> $L; ses 1 none "1m 30s 5ms" >> $L
u2ac-aa mitm-check
chk "C: accepted" "$(n /run/persist/u2ac-mitm-paused /run/u2ac-mitm-on /run/persist/u2ac-cert-fresh)" 0
has "C: said, minutes read" 'the car took the certificate (a session of 90 s)' /run/log/u2ac-aa.log
hasnt "C: no restart" 'killall' /run/stub.calls
fresh; ses 1 none "95s 1ms" >> $L; u2ac-aa mitm-check
has "C: seconds only" 'the car took the certificate (a session of 95 s)' /run/log/u2ac-aa.log

# D. the car's TLS leg never came up (a phone or network failure): not the car's verdict, not counted
fresh
ses 0 timeout "15s" >> $L; ses 0 timeout "15s" >> $L
u2ac-aa mitm-check
chk "D: not counted" "$(cat /run/u2ac-mitm.rej 2> /dev/null || echo 0) $(n /run/persist/u2ac-mitm-paused)" "0 0"

# E. each part of the log read once; a log cut shorter (cap_logs) is not read again from the start
fresh
ses 1 timeout "15s" >> $L; u2ac-aa mitm-check; u2ac-aa mitm-check
chk "E: read once" "$(cat /run/u2ac-mitm.rej)" 1
tail -c 120 $L > /tmp/cut && cat /tmp/cut > $L
u2ac-aa mitm-check
chk "E: cut log not read again" "$(cat /run/u2ac-mitm.rej) $(n /run/persist/u2ac-mitm-paused)" "1 0"
echo "mitm: pass=$pass fail=$failn"
