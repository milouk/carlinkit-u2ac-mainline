# r3 install runbook (from r2 recovery, dongle on the Mac's USB)

> The author's install log for one unit. `backup/...` paths are that unit's private flash dumps: take your own
> before anything else (`flash-r3.sh` reads the staging base from `U2AC_BACKUP`), and expect your hashes to differ.

Inputs: `<KV>/kernel-part.img` + `<KV>/rootfs.img` (each with .sha256, kernel and rootfs MUST be the same KV,
the rootfs carries that kernel's modules). Both staged vs backup/mainline_r2_20261126 (r2 kernel 5c5d518b…):
- **7.2.15 = default** (same series as the hardware-proven 7.2.10 + 5 weeks of stable fixes, ~355 KB headroom)
- 7.3.6 = latest stable (patch 0004 rebased in patches-7.3/, SYSCTL rename, ~340 KB headroom, QEMU-booted only) Recovery login root / `baseline` over NCM 192.168.50.2.

**Helper:** `mainline/stage/r3/flash-r3.sh preflight | kernel [--go] | wait | check | rootfs [--go] | verify`
(Mac side, copies with sha256 proof, runs the on-unit --dry-run, flash is written ONLY with --go, KV=7.3.6 for
the other kernel). Steps 1-5 below are exactly these.

0. **Rehearsal (r2 RAM), now largely covered by the emulator dry run (mainline/selftest):** unpack r3 rootfs to /tmp/r3, chroot, `u2ac-aa start` in dev mode
   (`: > /run/persist/u2ac-dev`), confirm wlan0 + AP-ENABLED + bluetoothd + hci0. Module order fixed
   (brcmfmac, wcc, then sdhci_esdhc_imx). r2's btbcm wants brcm/BCM.hcd (r3's patch 0006 asks BCM4358A3.hcd).
1. Preflight on unit: `sha256sum /dev/mtd0 /dev/mtd1 /dev/mtd2` == 11609a5b… / 9eb24cc9… / 5c5d518b…
   (else re-dump and re-stage: `stage_kernel.py --mtd0 cur_uboot256k.bin --mtd1 <mtd2 dump> …`).
2. `scp -O 7.2.15/kernel-part.img root@192.168.50.2:/tmp/`, then `flash-kernel --dry-run /tmp/kernel-part.img <sha>`
   then `setsid flash-kernel /tmp/kernel-part.img <sha> &` (writes mtd2, erases env, reboots,
   power-loss window ~30 s = Pi SPI rescue `~/u2ac_rescue/RESTORE_STOCK_KERNEL.sh`).
3. r3 boots to RECOVERY (rootfs MTD still holds the stock JFFS2 = not a baseline squashfs). Check
   `cat /proc/mtd` shows rootfs/customer/bootstate, `/proc/version` 7.2.15, cpufreq present.
4. `scp -O 7.2.15/rootfs.img root@192.168.50.2:/tmp/`, then `flash-rootfs /tmp/rootfs.img <sha from .sha256>`, then
   `reboot`. **This overwrites the stock 2024.10.31 rootfs** (backup:
   backup/mainline_r1_20261126/mtd3_stock_rootfs_2024.10.31.bin = flash 0x380000-0xffffff).
5. Rootfs boot with the Mac attached = **maintenance mode** (computer on USB answers on NCM): ssh
   `root@192.168.50.2` with the id_rsa key (or `baseline`). `u2ac-aa status`, `cat /run/log/u2ac-aa.log`,
   `iw phy phy0 channels | grep -A3 5180` (VHT80? -> hostapd-80.conf), dmesg for "Firmware rejected country".
6. Phone test: `u2ac-aa aa-now` (NCM drops) or unplug -> car. Pixel: pair "AutoKit" (BT), wireless AA.
   Calls: phone must already be paired with the car (direct HFP). Dongle never takes HFP.

Back to stock (from recovery): restore mtd2 (kernel) from backup/pre_mainline_20261126/mtd1.bin via
`flash-kernel --restore`, env from env-stock.bin, and flash 0x380000-0xffffff (rootfs+customer+bootstate)
from mtd3_stock_rootfs_2024.10.31.bin. Or the Pi SPI full-image path.

## Toggles after the install (persisted: `: > /run/persist/<flag>; persist save`, then reboot)
All of these are on the web UI's Settings tab too (Wi-Fi channel width, Options, Troubleshooting), next to the
Wi-Fi/Bluetooth names, paired phones and startup mode.
- `u2ac-bt-slowbaud`: download the BT patch at 115200 instead of the default 3 Mbaud (kernel patch 0007, as the stock
  firmware does it. ~5 s -> ~1 s). Use it if hci0 does not come up or `[uptime]` stamps show no gain.
- `u2ac-bt-0092`: newer Nexus 6P BT patch instead of the stock 0082 (test LE + pairing).
- `u2ac-wifi-80`: allow the 80 MHz AP (default 40 MHz: ample for AA, ~40 mA less while listening).
- `u2ac-dev` / `u2ac-aa-force`: maintenance / Android Auto forced (`u2ac-aa dev on|off|aa`).
- `u2ac-led-off`: status light dark (the WS2812B draws ~5-20 mA lit).
- `u2ac-ffs-chunk` (contents 512..16384): USB transfer size toward the car. 16384 default. A head unit that
  drops/re-powers USB in a loop (VAG reports, aa-proxy-rs #131/#144): `echo 512 > /run/persist/u2ac-ffs-chunk`.
  u2ac-aa's aa_conf writes it into aa-proxy-rs's `usb_gadget_write_transfer_bytes` at every relay start.
- `u2ac-mitm` / `u2ac-dpi` (120..150): MITM mode and the screen density, see "MITM mode" below (needs the keys).
- `u2ac-capture`: the next drive with MITM records what the car offers, then switches itself off (see "Capture" below).
- `u2ac-bt-visible`: discoverable over Bluetooth always (default: only while no phone is paired, or in a pairing window).
- `u2ac-trip-off`: no trip log (default on with MITM, see "Trip log" below).
- `u2ac-phone-off`: no phone upload during drives (the WireGuard peer in u2ac-wg.conf stays), see "Phone upload".
- `audio_max_unacked` (the "voice commands drop words" tweak) only acts with `mitm = true`. Our build runs aa-proxy-rs
  in passthrough (no head-unit certificates), so it is a no-op here and is not offered in the web UI.
  Confirm `iw reg get` shows GR. Never let aa-proxy-rs generate hostapd.conf (its template has TKIP = 54 Mbps cap).
Web UI: http://10.0.0.1 (AP) or http://192.168.50.2 (USB). aa-proxy-rs's own UI (no login, has shell-command
settings) listens on 127.0.0.1:8080 only: `ssh -L 8080:127.0.0.1:8080 root@10.0.0.1`, then http://localhost:8080.
SSH over the AP (10.0.0.1) is KEY-ONLY (`-s`): the AP password is the vendor default and root's the documented dev
default. Over USB (192.168.50.2) key or password. Change the AP password in the web UI (the phone learns it over BT).
Recovery login: no sftp-server in recovery any more -> use `scp -O`.
Recovery on request: `reboot-recovery` (or the web UI button) = ONE recovery boot (boot-slot request), the next
boot is the rootfs again. The old persistent CCPABOOT mark is now only flash-rootfs's "write unfinished" guard.

Mode detection: "computer on USB" = usb0 carrier + 192.168.50.100 answers ARP (or ping). A head unit that
runs cdc_ncm + DHCP (some Linux/Android units) would look like a computer and stay in maintenance: fix it
from the phone over Wi-Fi, web UI -> Mode -> "Android Auto always" (`u2ac-aa dev aa`). Note the guard: rcS
marks a boot good once NCM + ssh are up (on a car, or with no host within 1.5 s, once the USB probe has
decided: no NCM then), so a rootfs that boots but is unreachable later is NOT caught by it.
Escape for that case (no NCM, no AP, no UART input): Pi + SOIC clip, `mainline/rescue/FORCE_RECOVERY_SPI.sh`
(copy to the Pi's ~/u2ac_rescue, writes ONLY the bootstate block 0xFF0000 = CCPABOOT -> next boot = recovery,
two-read + U-Boot identity checks, read-back verify). Tested against a fake flashrom: only that block changes.

## Status light (WS2812B on GPIO1_IO03, module u2ac-ws2812, /sys/class/leds/rgb:status)
Stock colours (2024.10.31 /etc/rgbLight.conf): purple steady = starting. Cyan blink 500/100 = Android Auto
waiting for the phone. Blue blink 300/100 = the phone is in (AA TCP up), the car has not switched to Android
Auto yet. Green steady = the car took the accessory and AA is on its screen. Stock blinks it 1000/1000, which
read as "still connecting" in the car, so it is steady since 2026-11-27. Amber blink 1000/500 = fault
(radio, AP or BT did not come up: /run/log/u2ac-aa.log). Dim white steady = maintenance (computer on USB, or
dev mode). By hand: `echo 7f0000 > /sys/class/leds/rgb:status/color` (RRGGBB), `brightness` 0..255, `trigger` timer.

## USB at boot: car or computer (u2ac-usbprobe)
Car test 2026-11-27 (flight log): NCM was on the port from 2 s to 30 s, until aa-proxy-rs took it once the
phone was in, and SYNC 3 said "USB device not supported" for it. Now rcS's board hook (board-rcS.sh
board_usb_probe) first shows aa-proxy-rs's own MTP-stage identity (18d1:4ee1, bcdDevice 0x3008, "aa-proxy",
serial 0123456), served by u2ac-usbprobe (arm-imx6ul-u2ac/tools/u2ac-usbprobe.c, FunctionFS). A head unit asks
it AOA GET_PROTOCOL at once (SYNC 3: 33 ms after SET_CONFIGURATION), a computer never does. Verdict in
/run/u2ac-usbprobe, also in `u2ac-aa status` and the flight log:
- `car`: answered 2, port emptied 0.2 s later, no NCM this boot. The car next sees the MTP stage when the
  phone is in.
- `noaoa` (configured, 3 s silent): NCM as before and u2ac-aa's carrier/ARP test. A car there (one that waits
  for the driver before AOA) gets NCM taken off the port at once.
- `none` (nobody configured it within 1.5 s: a car still booting): rcS goes on (and marks the boot slot)
  without NCM, the probe keeps the port until 10 s. A late host is then a car (`car`) or gets NCM (`noaoa`, `/run/u2ac-usbprobe.how` = noaoa-late).
- `dev` (dev mode) or `failed` (the probe could not run): NCM exactly as before.
Measured on the unit in RAM 2026-11-27: the Mac configures it after 224 ms, `noaoa` at 3.2 s, NCM back.
A pyusb head unit got [2, 0] and the device left the bus 0.2 s later. Maintenance on a computer takes ~3.5 s
longer than before.

## Hands-free guard: incoming calls on SYNC 3 (aa-proxy-rs upstream, our PR #152)
- 2026-11-29: upstream took it as the config option `bt_hfp_guard` (was our AA_HFP_GUARD=1 environment variable),
  read at relay start, off by default, not used with `bt_sco`. aa_conf sets it from the guard switch at every
  relay start.
- 2026-11-28: the guard starts right after the phone's AA Wireless RFCOMM is accepted (one guard at a time)
  and the bootstrap no longer disconnects the phone (only the AA RFCOMM and the HSP stub close). Bench, real Pixel:
  guard connected 3.9 s after the phone's Bluetooth, before its hotspot join (was after the whole bootstrap,
  34 s after power-on in a car run, SYNC's own HFP ~20 s earlier). An AA restart still ends the guard and
  disconnects the phone first (clean next handshake).
Car test 2026-11-27: on an incoming call the caller could not hear the driver, outgoing calls were fine. The
Pixel's own records (adb `dumpsys telecom`, `bluetooth_manager`) put every call on the car's hands-free link,
never the dongle. The incoming one opened its audio link while still ringing (in-band ringing). SYNC 3's
"Use Phone Ringtone" fixes it, but the car resets that setting every drive, and Android 17 dropped the
developer option that turned in-band ringing off. Android's HeadsetService turns in-band ringing off for
every hands-free device while more than one is connected (`updateInbandRinging`, `+BSIR: 0`). So after the
Bluetooth bootstrap aa-proxy-rs (`bt_hfp_guard = true`, set by u2ac-aa) connects to the phone as a hands-free unit
with no features and sends `AT+ANDROID=SINKAUDIOPOLICY,2,2,2`: never active, no calls, no in-band ringing.
The phone stores that per device (seen in its database: call_establish, set_active_after_connection and
in_band_ringtone all NOT_ALLOWED) and refuses to make the dongle the active device (ActiveDeviceManager
`setHfpActiveDevice`), so calls stay on the car. No SCO listener on the dongle, so no audio can reach it.
A phone that refuses the policy (older Android) is disconnected and left alone.
- Log: `hfp-guard:` lines in aa-proxy-rs.log (flight log). With the car connected, `phone: +BSIR: 0` = in-band
  ringing off. Status: `u2ac-aa status` (hands-free guard: on|off).
- Off: `: > /run/persist/u2ac-hfp-guard-off; persist save`, then reboot.
- Bench 2026-11-27 (real Pixel, carsim): connected 2.7 s after the bootstrap, policy accepted, `+BSIR: 0`.
  After an AA session restart the phone resets the first 3 or 4 handshake attempts (it is still connected
  through the guard), and the reconnect takes the same 15 s as without the guard.

## MITM mode and screen density (web Settings "Car screen (MITM)", flags u2ac-mitm, u2ac-dpi)
aa-proxy-rs opens both TLS legs (it plays the car to the phone and the phone to the car), so it can rewrite the
car's screen density (`dpi`) and, later, read the car's sensors (speed, GPS). It needs four keys that are not in
the image (the rootfs patch is public): hu_cert/hu_key (shown to the phone) and md_cert/md_key (shown to the
car), in /etc/aa-proxy-rs = /run/aa-etc, kept in /run/persist/aa-etc. They are in the PRIVATE repo only,
mainline/keys/aa-proxy-rs/ (README.txt there: source, dates, install commands). The SYNC 3 checks the date of
md_cert: the old one (expired 2022-08) failed in the car on 2026-11-30 (both handshakes done, then silence).
Since then md_cert is Google's current CarService cert (valid to 2027-03-04), and the dongle keeps it fresh.
- aa_conf sets `mitm = true` only with the switch AND the four keys (switch on without keys: passthrough, logged).
  `dpi` from u2ac-dpi: 0 (the car's own), 120, 130, 140, 150. It applies at the relay start (a reboot).
- add_vendor_channel and sdr_ui_override_* are off (MITM only: a companion-app channel, a file in persist).
- carsim forces `mitm = false` in its test config (fakephone and mockhu have no TLS); `--env toml:mitm=true`
  overrides it. A MITM desk test needs Google's Desktop Head Unit (sdkmanager "extras;google;auto") on the Mac
  as the car over USB, and the real phone.
- Desk test 2026-11-29 (DHU 800x480 @160, real Pixel): the phone accepts hu_cert, Android Auto runs through the
  dongle. DHU checks dates and REJECTS the expired md_cert ("certificate has expired"); tested further with DHU's
  clock alone set to 2021. dpi 130: smaller UI, wider map pane, more streets. Relay CPU of one core over a ~110 s
  session: passthrough 6.4 %, MITM dpi 130 11.4 % (same screen), MITM 160 17.4 % (busier screen). The SYNC 3 is
  untested: **if it checks the date, every MITM session fails and there is NO automatic passthrough fallback**
  (aa-proxy-rs saw a finished handshake). Switch MITM off on the hotspot (http://10.0.0.1, Car screen), reboot.
- Cost: every byte both ways is decrypted and encrypted again on the one A7 core (no usable AES engine); the
  drive records' cpu field shows it. A failed TLS setup loses that session (aa-proxy-rs then stays in
  passthrough until it restarts).

## Car-side certificate refresh and the MITM safety net (u2ac-home cert step, u2ac-aa mitm_check)
- At a start near home (the home upload's Wi-Fi) a check is due about monthly (30 starts at home), at every
  start within 60 days of the cert's end, every 5th start after a network error and every 10th after a bad
  file. That start's window gets 8 s instead of 4 s (U2AC_HOME_CERT_S). Off: `: > /run/persist/u2ac-certcheck-off`
  or the web switch "Keep the car-side certificate fresh". By hand: `u2ac-aa cert-now` or web "Check now" (the
  hotspot stops for those seconds).
- The step: DNS from the network's DHCP into /run/resolv.conf (the image links /etc/resolv.conf there),
  u2ac-certfetch (mainline/certfetch, mbedTLS, trusts only its embedded web roots) gets certificate.pem from
  iscle/android-auto-certificates (Google's CarService cert re-extracted from each Android Auto build, another
  source can go in /run/persist/u2ac-cert.url) and compares its end date with ours. Only a newer one gets its key
  fetched and the full check: chains to the pinned Google Automotive Link root, matches the key, valid by the
  server's HTTP Date. Then the leaf and key replace md_cert/md_key, the old pair stays as md_*.prev.pem and
  /run/persist goes to flash before any session. Measured on the unit 2026-11-30: 1.2 to 1.6 s for the step
  (one HTTPS request when ours is the newest), the whole window 5.6 s with two log uploads.
- State: /run/persist/u2ac-certcheck `last=EPOCH res=ok|new|bad|neterr after=EPOCH n=N`. `u2ac-aa status`
  and the web MITM panel show the installed serial, its end, the last check and this boot's result.
- Safety net (every saver tick while MITM is on and no session has lasted 60 s yet): a session the car ends
  within 30 s of the car-side handshake with `read_input_data: timeout`, twice in a row, means the car rejects
  our cert. A newly fetched one: back to md_*.prev.pem, its serial in u2ac-cert-rejected (never taken again).
  Otherwise MITM pauses (u2ac-mitm-paused holds the serial): passthrough at once and at every start while that
  cert is installed. A newer cert, or MITM switched off and on, tries again. `u2ac-aa mitm-check` runs one check.

## Capture, Bluetooth visibility, hotspot auto-joins (u2ac-aa aa_conf, capture_extract, pair_window, wifi_autojoin)
- Capture (web "Record what the car offers", `u2ac-aa capture on|off|show`, flag u2ac-capture): at the next relay
  start with MITM, aa_conf turns aa-proxy-rs's packet log on (`pkt_debug`, filtered to decrypted input of the control,
  sensor_source and input_source channels, pings 0x000b/0x000c out, payload dumps 64 B, hexdump off). 120 s into the
  first live session (instead of 60 s) the flight log slot is written with why=capture and a `=== capture` section:
  aa-proxy-rs's saved service discovery response (`/data/aa-proxy-rs/last-service-discovery-response.json`, after our
  changes, so only the density is ours) plus a digest of the packet log (per kind the first 2 of each shape, 40
  steering-wheel inputs, counts). Then the flag goes (state_save force, once, in the session) and
  /run/persist/u2ac-capture-done records the slot. In the car: once Android Auto is up, parked, press each
  steering-wheel button once within 2 minutes. Read it with `u2ac-aa capture show`. No MITM = nothing recorded, the
  flag waits.
- Bluetooth visibility: aa_conf sets `advertise` (discoverable, no timeout) only while no phone has a link key, or with
  u2ac-bt-visible. Otherwise the web page's "Pair a new phone" runs `u2ac-aa pair-window 120` = `btmgmt discov yes
  120` (the kernel ends it). Pairable stays on as aa-proxy-rs sets it, so a known phone can still re-pair
  (JustWorksRepairing), and a device that already knows the address could pair too. BlueZ stores `Discoverable` in
  its adapter `settings` and restores it at start (advertise had stored true, seen 2026-12-01): state_restore sets it
  false before bluetoothd starts while the dongle should be hidden. Tested on the unit: DHU runs with advertise
  false (the Pixel reconnects as a known phone), `btmgmt discov yes 20` on and off by itself.
- The companion app's two ways in stay off: `add_vendor_channel = false` and `enable_companion_bt = false`, enforced by
  aa_conf at every start (a config.toml saved before they existed gets them).
- Hotspot auto-join (aa-proxy-rs #153): every 30 s in car mode, wifi_autojoin reads new AP-STA-CONNECTED lines from
  hostapd.log. A station whose address (ARP) has no TCP entry to 5288, 80 or 22 within 60 s = the network saved on a
  device with auto-connect: logged, counted in /run/persist/u2ac-autojoin ("COUNT EPOCH|x"), shown as a banner on the
  Settings tab until dismissed. The first one in a boot is saved at once (state_save force): a drive ends with the
  power cut inside a session, where the saver never writes (seen 2026-12-02: the user's laptop joined in 4 drives).
- Trip log (web "Trip log", on with MITM unless u2ac-trip-off): aa_conf turns the packet log on for sensor_source only
  (the capture logs a superset). relay_tick, every 30 s in car mode before cap_logs, reads each new byte of the relay
  log once into running totals in /run/u2ac-relay.st: sessions, errors, rings (the drive record and the exporter's
  counters use them now: whole-log greps undercounted once cap_logs cut the log, the 34 min capture drive recorded no
  session) and the trip from the sensor batches: distance (speed integrated, gaps over 5 s skipped), top speed, moving
  and stopped-in-Drive seconds, stops, harsh braking (<= -3.5 m/s2) and hard acceleration (>= 3 m/s2), night seconds,
  fuel level and range, a mask of the sensors seen. Location batches are counted only, coordinates are never kept:
  the flight log's copy of the relay log drops the packet log (pkt_strip), the capture digest and the web log page
  mask coordinates. The trip rides on each D1 record (km vmx mv id st hb ha nt sn fu fr; a T1 line when D1 would pass
  255 bytes), u2ac-home uploads it as u2ac_drive_* (sensors as u2ac_drive_car_sensor{sensor=...}), u2ac-metrics shows
  the live u2ac_trip_*. SYNC 3 (capture 2026-12-02) offers speed, gear, night mode, driving status, fuel and location;
  DHU sends night mode and driving status only. Packet log for sensors on the unit: 5.0 % relay CPU (DHU run).

## Flight recorder (car runs survive the ignition)
Car mode writes the logs (u2ac-aa, aa-proxy-rs, bluetoothd, hostapd, dmesg, TCP/USB state) gzip'd into the last
1 MiB of the rootfs MTD (board.env FLIGHTLOG_SIZE, which build.sh keeps the squashfs out of; 8 slots x 128 KiB,
oldest reused, squashfs bytes_used checked before every write; the next slot is erased ahead of time outside
a session, so the write inside one only programs pages, no erase stall):
90 s after start, 60 s into each live AA session, 5 s after a session ends, every 2 min while no session if
aa-proxy-rs logged. Back on the Mac (maintenance): `ssh root@192.168.50.2 u2ac-aa flightlog` (list),
`u2ac-aa flightlog last` (or SEQ) prints one. Off: `: > /run/persist/u2ac-flightlog-off; persist save`.

## Car test without the car (mainline/carsim)
`mainline/carsim/run.sh [--consent S] [--bin aa-build/out/aa-proxy-rs] [--hu --no-zlp]`, dongle in maintenance:
the Mac plays the head unit over USB (pyusb: AOA GET_PROTOCOL/strings/[consent wait]/START, VERSION_REQUEST,
echo frames 64..16384 B, 3 MB bulk), fakephone on the dongle plays the phone (aa-proxy-rs direct-TCP mode).
RAM only, NCM comes back after --dur. Logs in carsim/out/. 2026-11-26 it reproduced the car failure: v1.3.0
waits 6 s for ACCESSORY_START (MTP stage) and io_loop 8 s for the switch, so a car that asks the driver
first (SYNC 3 "Enable Android Auto?") got the gadget torn down and the phone dropped (then the BT handshake
again = the cyan blinking until a manual connect). The fix (our PR #151) is upstream since 2026-11-29 as
config options: `usb_gadget_accessory_start_wait_secs` (our 90), `usb_gadget_enable_wait_secs` (our 30), the
switch wait derived from them (8 + 84 x 2 + 25 = 201 s), AOA/ep0 events logged at info, and car->dongle reads
per max packet (a car without zero-length packets stalled 512/4096/8192-B frames). A relay that is not flashed
yet runs with these on the old config: `--env toml:usb_gadget_accessory_start_wait_secs=90` etc.
2026-11-29 carsim caught an upstream race in that rework: io_loop (its own runtime) computed the switch wait
~10 ms before tokio_main stored the configured waits, so in direct TCP mode (fakephone: io_loop waits for the
car first) the first session got 8 s and was torn down mid-consent. In the car the phone's TCP comes first, so
it never showed there. Our fix stores the waits in main() before both runtimes start (upstream 65b41ec, PR
#155, merged 2026-11-30, first carried as aa-build patch 0001). carsim passes with it (consent 15 s, bulk 2.72 MB/s).

## Re-flash the rootfs later (from the r3 rootfs, dongle on the Mac)
`flash-r3.sh to-recovery` (one recovery boot, writes a bootstate request), then `wait`, `check`,
`rootfs [--go]`, `verify`. The kernel stays. The rootfs's modules must come from the same kernel tree.

## Before staging a new build
`sh mainline/selftest/run.sh mainline/out-<KV>/nousb/rootfs.img` (Docker, armv7 under qemu-user, no dongle):
binaries load, boot slots under the RECOVERY busybox, web UI endpoints + auth + injection, `u2ac-aa start`
dry run (car / computer / dev). Must end `selftest: 0 failure(s)`.

## Start-up time (car runs, flight log; `u2ac-metrics` reports the same steps as u2ac_aa_event_seconds)
- 2026-11-28 drive (rootfs 0cb82a90): car on the port at 2.4 s, radios 5.7, AP 8.9, BT up 12.1, aa-proxy-rs
  first line 13.8, phone on Bluetooth 15.0 (1st try), phone on the hotspot 22.7 (7.3 s, 11.7 s the drive
  before: phone side), Bluetooth wrap-up until 25.4, Android Auto data 27.2. SYNC waited ~24 s for the dongle.
- Causes on our side: xz squashfs reads on the single core (bluetoothd 2.1 s cold / 0.3 s cached, aa-proxy-rs
  2.2 s / 0.01 s; its 4.7 s pre-read lost the race), and aa-proxy-rs finishing the Bluetooth wrap-up (phone
  disconnect ~2.4 s) before it starts USB. Fixes (rootfs 4b1bf7ae): D-Bus at once + the BT stack read first,
  aa-build patch 0005 (wrap-up in the background, upstream since 2026-11-29 as the default), "BT: address set" stamp, hostapd -t timestamps.
- Not ours: the phone's hotspot join (two associations per start in both logs) and SYNC's projection start.
- 2026-11-28 two drives on rootfs f931b806 (early relay, zstd relay, NOR boost, guard 0006): radios 7.1 and
  7.5 s, BT up 9.6 and 9.8, relay first line 11.2 and 11.5, phone on Bluetooth 11.5 and 11.8 (was 14.0), phone
  on the hotspot 17.2 and 23.4, Android Auto data 23.3 and 25.3 (was 27.2 to 30.1). In the faster drive the car
  was the last step: the accessory gadget was on the port at 18.8 s and SYNC enabled it at 23.3. In the slower
  one the phone joined the hotspot, left it 2.4 s later and joined again (9.7 s from the credentials to its
  connect report, 3.3 s in the other drive). The phone also reset the hands-free guard link then, and the guard
  was back 5 s later (27.4 s). No radio repairs, kernel log clean.
- Left on our side: the relay is launched at 7.4 s but waits for its unpack (nice 10, next to the radio
  bring-up), which ends at about 10.7 s, so the first Bluetooth try comes ~1.7 s after BT is up.

## Boot I/O: zstd-packed relay, slow NOR (measured 2026-11-28)
- NOR reads at 2.8 MB/s (`dd /dev/mtd3`, 6 MB in 2.14 s: single SPI at 29 MHz, CPU copies). xz decoding of the
  15.7 MB aa-proxy-rs took another 2.75 s at 900 MHz. Now the image keeps it zstd-packed (board.env ZSTD_PACK,
  /usr/lib/zbin/aa-proxy-rs.zst 5.95 MB, /usr/bin/aa-proxy-rs -> /run/zbin) and u2ac-aa's zbin_unpack unpacks it
  first thing at boot with u2ac-unzstd (0.86 s): ~4.5 s -> ~3.0 s of CPU. Rootfs 11.04 MB (limit 11.93 MB).
- NOR clock: the DT's 29 MHz is 24.75 MHz on the wire (99 MHz / 4). The NOR answers READ SFDP (rev 1.06):
  MX25L12835F/45G class, not the SFDP-less 12805D its ID also matches, so READ (0x03, used without
  m25p,fast-read) is rated to 50 MHz. Board module u2ac-qspi-boost sets 49.5 MHz (198 MHz / 4) from the start of
  the boot until the relay is in RAM, then rmmod restores 24.75 MHz (all later writes at the old speed, recovery
  never loads it). Bench (RAM): 3 full rootfs + kernel reads at 49.5 MHz, checksums equal to the flashed images,
  rootfs read 4.73 s -> 2.87 s. Off: web Troubleshooting "Fast flash reads at boot" (u2ac-qspi-normal).
- Not done: Thumb-2 build (-20% binary, only 0.25 s less xz, worse BCJ), CPU overclock (900 MHz = the top fused
  grade, beyond is out of spec), NOR quad mode (board wiring of IO2/IO3 unproven).

## Home upload (u2ac-home, web Settings "Home upload", file /run/persist/u2ac-home.conf)
- What: the `=== metrics` part of each flight-log slot (u2ac-metrics text taken during the drive) goes to a
  Prometheus Pushgateway on the home network, one group per slot (`job="u2ac"`, `log_seq="<seq>"`, HELP
  lines dropped, `u2ac_flightlog_seq`, `u2ac_flightlog_info{why}` and `u2ac_flightlog_written_seconds` added).
  Uploading seq N deletes seq N-30 from the gateway (Prometheus keeps the history). Grafana dashboard:
  `mainline/tools/grafana/u2ac-drives.json` (datasource variable `ds`).
- When: the car cuts USB power at switch-off, so at the START of the next drive. `u2ac-home prep` reads the
  unsent slots while the radios load, and u2ac-aa's home_window runs `u2ac-home push 4` after the radio
  bring-up and before ap_up: one directed scan on the channel it was found on last time (0.07 s on the unit),
  else 2412/2437/2462/5180-5240, then wpa_supplicant (stored PMK, that BSS and channel only), udhcpc, a POST
  per slot, wpa_supplicant stopped, address removed, wlan0 down. Boxed to 4 s (`U2AC_HOME_S`), enforced by
  u2ac-aa too. The phone gets the hotspot's details ~6 s after the radios are up, so the hotspot is ready
  before it is needed. Away from home it costs ~0.1 to 0.4 s before the hotspot, nothing the phone sees.
- By hand: `u2ac-aa home-now [all]` (web "Upload now"): stops the hotspot, uploads (20 s box, a full scan
  if needed), brings the hotspot back. `all` sends every slot again.
- Marks: the last seq sent goes to /run/persist/u2ac-home.sent (flash only outside a session, so not in a
  car) and into the next slot's header as `home=SEQ` (fl_write), which a drive does write. prep takes the
  newer of the two. Re-sending a slot is harmless (same group, same values).
- Address: DHCP asking for the last lease (u2ac-home.lease). OpenWrt's dnsmasq pings an address ~3 s before it
  offers it to a client without a lease, so in the 4 s box the last lease is used as it was once DHCP has had
  1 s. Measured 2026-11-28 at the desk (OpenWrt 2.4 GHz ch 6 at -72 dBm, from hotspot mode, 4 slots): 6 of 6
  sent, 2.5 to 4.6 s, join ~0.5 s (one association reject + retry adds ~1 s), DHCP 0.08 s for a known client.
  The mark is written before leaving the network, and u2ac-aa gives that 2 s past the box.
- Only WPA2-PSK (no SAE in this wpa_supplicant: WPA3-only networks fail, transition mode works). The web UI
  keeps only the PMK (wpa_passphrase), never the password. The server is an IPv4 address (no DNS). The
  outcome is in `u2ac-aa status`, the flight log and the metrics (`u2ac_home_upload_*`).
- Tests: selftest/hometest.sh (queue, upload order, prune, marks, absent network, join timeout, server
  error, against an nc Pushgateway stand-in) and dry.sh SCEN=carhome (at boot: before the hotspot, mark in
  the next slot).

## Phone upload (u2ac-home phone, web Settings "Upload through the phone", file /run/persist/u2ac-wg.conf)
- Why: the car parks out of the home Wi-Fi's reach, so the home upload never ran from the car (every start
  "not in range"). The phone is in the car on every drive.
- How: the phone's Bluetooth tethering (its switch must be ON in the phone: Settings, Network and internet,
  Hotspot and tethering, Bluetooth tethering) gives the dongle internet, and the dongle's OWN WireGuard peer
  then reaches the home server. Android sends tethered traffic around the phone's VPN, so the phone's WireGuard
  cannot carry it. u2ac-pan (mainline/pan, 47 KB, no bluetoothd/D-Bus) opens L2CAP PSM 15 to the phone on
  Bluetooth now (the drive's AA phone among known_devices, `btmgmt con`), does the BNEP setup PANU -> NAP and
  hands the link to the kernel's bnep module as bnep0. Then udhcpc on bnep0 (home-dhcp.sh with U2AC_DHCP_DIR),
  `ip link add wg0 type wireguard`, `wg setconf` (mainline/wg, wireguard-tools 1.0.20250521, 107 KB, which
  resolves the endpoint name with the phone's DNS), the tunnel address as /32 and a route to URL's host only.
  Then a POST per slot, wg0 deleted and the PAN link ended (the phone's "tethering active" notification goes).
- The phone on the home network (its Wi-Fi at home or in the garage): the home router does not loop its own
  public address back in, so WireGuard to the public endpoint cannot work from inside. Before any tunnel, each
  run adds a route to URL's host via the phone and asks the Pushgateway's `/-/healthy` (2 s). An answer means
  the phone is home: the POSTs go straight there, no tunnel. On mobile data the private address goes nowhere,
  the check times out and the run goes on with WireGuard. Only a private URL host (10/8, 172.16/12,
  192.168/16) is tried this way.
- When: the saver loop, 3 min into a live session, then every 10 min while it lasts, in the background (nice
  10, box 60 s). A failed run goes again 1 min after it ended, at most twice in a row, so a short drive gets
  three tries. Then the 10 min pace again until a run works. The saver reads each run's result (the file goes
  before the run) and takes `k >= ph_at`, so a tick that was not live right then does not skip the run for
  the whole drive. By hand: `u2ac-aa phone-now` (web "Send now"), works in maintenance mode too.
- Outcome letters: each run appends one letter to /run/u2ac-home/phone/codes and dr_rec writes the last 12 on
  every drive record (`ph=`), so the reason survives the power cut. The next upload sends them as
  `u2ac_drive_phone_runs{result}`, and `u2ac-aa status` shows them as "(runs: ...)". p pushed through WireGuard,
  l pushed over the home network, n nothing new, b phone away or its tethering service absent, t link refused,
  o the phone ended the link (tethering off), d no address, g WireGuard did not start, w no handshake, s the
  server did not take it all, m modules, x the setup (server, peer file, paired phone).
- Peer: the wg-easy client file (wg-quick format). The web page splits it into fields (the action body takes
  no line breaks) and the CGI writes /run/persist/u2ac-wg.conf (0600). u2ac-home ignores its AllowedIPs, DNS
  and IPv6 address: AllowedIPs = URL's host /32, so the tunnel reaches the Pushgateway's host and nothing
  else. Off: /run/persist/u2ac-phone-off (web checkbox). "Forget the peer" deletes the file.
- A new tunnel every run: a wg0 left by an interrupted run is deleted first, and so is a PAN link left by one.
  The upload waits for the handshake (one ping starts it, `wg show wg0 latest-handshakes`, 8 s). If none comes,
  a second new tunnel is built once, and the tunnel is deleted after the upload either way. Children under
  busybox `timeout` get the run lock closed (9>&-), since timeout's watcher process outlives its command briefly.
- Marks: this boot's own slots (from /run/u2ac-fl.first, written by fl_write) go again on every run, because
  their drive records grow until the power goes. The mark moves only past older slots. A drive never writes
  /run/persist, so dr_rec puts `hm=SEQ` on each drive record and prep reads the highest hm of the unsent
  slots back. Each drive's slot goes up to ~6 times an hour while driving and once more, final, on the next
  drive. Older drives are not re-sent, so their alerts do not fire again.
- Kernel: CONFIG_BT_BNEP=m (module only) and CONFIG_WIREGUARD=m with CONFIG_NET_CORE=y (its menu). WireGuard's
  bool select DST_CACHE is built in, so this needs the kernel flash (zImage +1.6 KB, 362,881 B headroom under
  this unit's 0x304bf8). QEMU 2026-12-10: the new kernel reaches the recovery shell in 1.2 s, wireguard.ko and
  its 6 dependencies load, two wg interfaces on 127.0.0.1 handshake and pass traffic.
- Seen at the desk 2026-12-10 (old kernel, bnep.ko from RAM): u2ac-pan up to the Pixel 9 in 1.5 s. With the
  tethering switch off, Android accepts the BNEP setup and drops the link within ~1 s (no address). With it on:
  DHCP from the phone (a 10.27.x.x/24, clear of the hotspot's 10.0.0.0/24), HTTPS to GitHub through it.
- Flashed 2026-12-10 (kernel #10, kernel-part f4606e4b staged against backup/r3_20261210, rootfs 5e1c9dd8):
  `u2ac-aa phone-now` at the desk sent 8 logs (seq 40-47) in 17.1 s: "Bluetooth 8.72 s" (that figure also held
  reading the 8 slots and the first module loads, reported apart as "logs read" since), address 0.78 s, WireGuard 0.91 s with the handshake, one
  tunnel. Afterwards no wg0, no bnep0, no PAN link, no resolv.conf and no key file in RAM.
- First drives 2026-12-10 evening: the first (18 min) uploaded through the phone twice by itself, 3 and 13 min
  in. The next two (5 and 8.5 min, the trip back with a stop) had one try each and neither reached the server,
  with no trace left: the reason was only in the RAM log. Hence the outcome letters and the quicker retry. At
  the desk the same night, with the phone on the home Wi-Fi: the link, the address and internet through the
  phone worked, the 4 handshake initiations to the public endpoint never arrived (the server's receive counter
  did not move), and the server's home address answered straight through the phone. Hence the home network way.
- Tests: selftest/phonetest.sh (peer file parsing, marks across runs and boots, hm= read back, phone away,
  tethering off, WireGuard start failure, no handshake, server error, switched off, one run at a time, metrics,
  the home network way, every outcome letter, ph= on a drive record sent as u2ac_drive_phone_runs). The dry
  run checks ph= on the drive records in the car modes.

## Drive records, wall clock, reboot cause (u2ac-aa dr_rec, u2ac-home, u2ac-metrics)
- Drive records: a slot's gzip stays in its first 64 KiB, and the second 64 KiB (erased with the slot) gets one
  256-byte line per minute (every 5 min after 120 lines) from the saver loop, programmed into erased NOR, so no
  erase and no stall in a session. Keys: up, t, ls (live s), ses, err, ring, rst, rep, tmax, smin, sta, dev
  (distinct hotspot stations), join, txf, rx, tx, mem (kB), cpu (%). `u2ac-aa flightlog SEQ` prints them after the
  logs ("=== drive records"). The last line is the drive's summary: u2ac-home sends it as `u2ac_drive_*`.
- Wall clock: the dongle has no RTC and never sets its clock (the relay's and hostapd's log stamps are read as
  seconds since power-on). The home upload reads the Pushgateway's HTTP `Date:` and keeps the offset in
  /run/u2ac-clock. Slot headers (`t=`) and drive records of that boot then carry wall time, and the upload adds
  `u2ac_drive_start_timestamp_seconds` / `u2ac_drive_end_timestamp_seconds`. Only drives that start at home
  get times.
- Reboot cause: WDOG1 WRSR (0x020BC004, read-only) at boot: POR = power-on, TOUT = watchdog timeout, SFTW =
  software reboot or kernel panic, in /run/u2ac-reset and `u2ac_last_reset{cause}`. Failed boot attempts from the
  boot-slot counter: `u2ac_boot_failed_attempts`.
- Alerts (Prometheus rules, mainline/tools/grafana/u2ac-alerts.yml): slow start (> 40 s), no Android Auto in
  90 s, drops, repairs, more than one hotspot device, 75 °C, watchdog restart or failed boots, no upload in 7 days.
  Each looks only at groups pushed in the last hour, so a drive alerts once.

## Car-off sleep (u2ac-aa car_sleep; web Options "Sleep when the car is off", flag u2ac-sleep-off)
- After a live AA session, once the car has not used the USB port (UDC not "configured") for 90 s
  (`U2AC_SLEEP_S`) and no session runs: aa-proxy-rs stopped (no more Bluetooth calls pulling the phone onto
  the hotspot), hostapd + udhcpd stopped, wlan0 down, BT controller powered off, light off, a flight-log slot
  ("sleep"). The port then shows the boot's MTP-stage identity (board-rcS.sh `usbprobe_up 3600000 3000`): the
  first host that configures it wakes the dongle by a reboot (car = AOA GET_PROTOCOL, computer = noaoa).
- A car that is on but idle on USB for 90 s (the phone stayed away) also sleeps: it configures the probe at once,
  so that costs one reboot. `u2ac-aa sleep-now` sleeps by hand. Status: `u2ac-aa status`, metric u2ac_sleeping.
- Verified on the unit 2026-11-28 (RAM copy): sleep-now, mockhu saw 18d1:4ee1 at 3.7 s, GET_PROTOCOL -> reboot,
  back in maintenance mode. Selftest: sleeps in car/carncm only. Power saved not measured yet (USB meter).

## Radio watch (u2ac-aa radio_watch, every 5 s in the saver loop; `u2ac-aa watch` runs one check by hand)
- hostapd gone, or wlan0 re-created by brcmfmac's own crash reset (new ifindex) -> AP again (hostapd, address,
  DHCP, txpower). wlan0 missing 60 s -> the SDIO host 2190000.mmc is re-bound. bluetoothd/D-Bus gone -> started
  again, then aa-proxy-rs restarted outside a session. hci0 missing 30 s -> serdev serial0-0 re-bound, the BD
  address set after the kernel's 2 s auto power-off (set inside that window, mgmt lost the controller).
- Each repair at most 8 times a boot, 30 s apart (`U2AC_WATCH_GAP` cs). Amber while a radio is down.
  `: > /run/u2ac-watch/off` stops it for this boot. Repairs show in `u2ac-aa status` and the flight log.
- Verified on the unit 2026-11-27 (RAM): hostapd killed (AP back in 4.4 s), brcmfmac unbind/bind (the re-probe
  hung on the still-running chip, the 60 s SDIO host re-bind recovered it in 1.3 s, then AP again), bluetoothd
  killed (back in 0.3 s), hci_uart_bcm unbind (back with its stable 38:BA:B0 address, twice).
- Not covered: a chip that hangs without the kernel noticing (no crash mailbox, wlan0 stays); only the next
  power cycle helps there.

## Known limits (reviewed 2026-11-27, not fixed on purpose)
- Recovery is not left on its own within one power cycle: 3 boots in a row cut off before rcS marks them good
  (~5-6 s after power-on: the USB probe decided, then NCM + ssh up or no NCM) make the 4th boot a recovery
  visit, and recovery waits
  for a computer. The next power cycle boots the rootfs again (the visit resets the count). Any boot that gets
  past rcS resets the count, so it takes 3 consecutive cut-short boots. Fixing it = the recovery init, i.e. a
  kernel flash.
- A phone that hangs up right at the start of a session (it waited ~10 s for a slow car side: DHU run 2026-12-01)
  leaves aa-proxy-rs at 100% of the core until its 15 s read timeout, then the next session starts normally
  (upstream behaviour, also with the flashed build).
- A FROZEN aa-proxy-rs (runtime stuck in the kernel, never seen in testing) is only logged by its watchdog
  ("tokio runtime has not ticked"), not killed. The supervisor restarts it only when it exits.
- Power cut during a persist write loses the archive (pairings): writes happen only when something changed
  (verified: a full phone session leaves BlueZ's info/attributes/settings byte-identical, only cache/ changes).
  `persist load` restores an archive completely or not at all (selftest 2c), never the part written before
  the cut, and a save before `state_restore` ran (radios failed at boot) keeps the archived pairings.
- The repo rebuilds the flashed rootfs: fresh upstream OCBM_BASE + ocbm-u2ac.patch -> identical tree (626
  entries, contents, links, modes. 2026-11-27). Only file times differ (mksquashfs keeps checkout mtimes).

## After the first car test (measured experiments, one at a time, audit/ROUND2_*.md)
- CPU: during a session u2ac-aa sets `performance` + cpuidle state2 off, `ondemand` otherwise (log: "cpu: session").
- NOR at 49.5 MHz fast-read (DT, ~0.7-1 s boot): first measure reads 5x sha256 vs the image (ROUND2_BOOT 3.4).
- zstd rootfs (-no-fragments, 12.26 of 12.98 MB, ~2 s boot, needs SQUASHFS_ZSTD back in the kernel).
- Idle policy (ROUND2_POWER §1: AP off after 10 min without a phone, probe known phones, ~6x less idle draw).
- aa-proxy-rs: pipelined FFS writes, RX chunk 4096 (ROUND2_PERFORMANCE #3/#10). brcmfmac single-IRQ + idletime (#5/#7).
- Boot order (measured 11-26 on the unit: radios up 6.6 s, BT up 11.7 s in maintenance): the aa-proxy-rs
  pre-read (15 MB from the xz squashfs) runs alongside the module loads and bluetoothd's start, and squashfs
  has one decompressor. Try starting it after `radios up` and compare the `[uptime]` stamps.
- Overcommit: measure aa-proxy-rs VmSize/VmRSS. v1.3.0 dropped the 1 GiB arena, so overcommit_memory=1 may go.
- Known phones: u2ac-aa seeds /etc/aa-proxy-rs/known_devices at every boot from the BlueZ pairings that hold a
  link key (aa-proxy-rs dials only that list, its own record comes only after a full BT handshake).
- timeout_secs = 20 (upstream 10): the stall check (both directions must move within timeout_secs). The effective
  silence limit is 15 s: io_tokio.rs read_input_data has a fixed 15 s read timeout per direction.
- Measured 2026-11-27 with the real Pixel (carsim PHONE=1, the Mac as the car): auto-dial from known_devices ->
  BT up 18 s -> phone TCP 29 s -> car AOA + VERSION_RESPONSE from the Pixel. The Pixel closes its TCP if the car
  sends nothing for ~10 s, so a first-time SYNC "Enable Android Auto?" answered after >10 s costs one automatic
  round (re-dial ~20-40 s). The car remembers the answer, the second round goes through.
- Phone: keep "Phone calls" ON for AutoKit on the Pixel (the dongle wakes the phone through its HSP AG). The daily
  phone first in /etc/aa-proxy-rs/known_devices (an absent first entry costs ~5 s each boot).
