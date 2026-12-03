<p align="center">
  <img src="docs/img/u2ac-overview.svg" alt="An Android phone connects to the U2AC dongle over Wi-Fi and Bluetooth, and the dongle relays Android Auto to the car over USB" width="860">
</p>

<h1 align="center">U2AC mainline</h1>

<p align="center">
  Current Linux and wireless Android Auto for the Carlinkit <b>U2AC "AutoKit"</b> dongle<br>
  <sub>Linux 7.2.15 · BusyBox · BlueZ · hostapd · <a href="https://github.com/aa-proxy/aa-proxy-rs">aa-proxy-rs</a> · GPL-3.0-or-later</sub>
</p>

---

The U2AC is a small, cheap Carlinkit adapter sold for wireless CarPlay and Android Auto. This project replaces its
factory software (Linux 3.14 and a closed Android Auto engine) with mainline Linux, and the dongle then does one
job: wireless Android Auto. Your phone connects to it over Bluetooth and 5 GHz Wi-Fi, and the dongle plugs into the
car's USB port, where it looks like a phone connected by cable.

I use it every day in a Ford with SYNC 3, with a Pixel 9 on Android 17. It's also on the
[aa-proxy supported hardware](https://aa-proxy.github.io/docs/supported-hardware) list.

> **Before you start**
> * Flashing removes the factory software, so CarPlay is gone.
> * It only works on U2AC units with the Broadcom BCM4358 radio. Other Carlinkit models can look the same and use
>   different chips. Check yours first.
> * A mistake while flashing can leave the dongle dead until you rewrite its flash chip with a clip.

<p align="center">
  <img src="docs/img/u2ac-board.jpg" alt="A U2AC opened up: the circuit board in its black case, board marking A15 V06.2, with the Macronix 25L12835F flash chip on the left" width="300"><br>
  <sub>The unit this runs on, opened up (board A15 V06.2, its unit label blacked out).</sub>
</p>

## What you get

* Android Auto comes up by itself when you start the car. The dongle calls every paired phone at start.
* Calls and the microphone stay on your car's own Bluetooth. The dongle never carries call audio.
* A fix for Ford SYNC 3 losing the microphone on incoming calls.
* A settings page you can open from your phone or computer.
* A status light that tells you what it's doing.
* Logs of each drive, kept on the dongle, so you can find out later why one went wrong.
* It restarts the Wi-Fi or Bluetooth chip by itself if one of them crashes.
* Optionally, drive statistics in your own Grafana.

## What works

Confirmed in my car: start-up, reconnecting to the phone, Android Auto on the car screen, incoming and outgoing
calls with a working microphone, the faster start-up, no "USB device not supported" message, the status light,
settings that survive power cuts, recovery, and the home upload. Android Auto shows up about 23 to 28 seconds after
switching on, and a good part of that is the phone joining the Wi-Fi.

Not yet tried in a car: the sleep when the car is off (my SYNC 3 cuts USB power at switch off, so it never gets the
chance) and MITM mode.

## The status light

| Light | What it means |
|---|---|
| Purple | Starting up |
| Blinking cyan | Waiting for your phone |
| Blinking blue | Phone connected, waiting for the car |
| Steady green | Android Auto is on the car screen |
| Blinking amber | Wi-Fi or Bluetooth didn't start |
| Dim white | Plugged into a computer (maintenance mode) |
| Off | Asleep, or switched off in settings |

## Settings

Join the dongle's Wi-Fi and open `http://10.0.0.1`. When it's plugged into a computer, use `http://192.168.50.2`
instead. With mobile data on, your phone sends the browser over mobile data, so turn it off for a moment.

Changing anything needs the dongle's access code. A computer on the USB port shows it on the Settings tab.

From there you can check status and logs, change the Wi-Fi name, password and channel width, manage paired phones,
pick how it starts up, set up the home upload and switch features on or off.

Once a phone is paired, the dongle stops showing up in other phones' Bluetooth lists. To add another phone, press
Pair a new phone on the Settings tab and pair within 2 minutes.

If you joined the dongle's Wi-Fi to open the settings page, turn off auto-connect for that network on the phone. A
phone that joins it by itself can keep Android Auto from starting. The Settings tab warns you when it sees that.

## Extras

### Hands-free guard

Ford SYNC 3 set to its own ringtone loses the microphone on incoming calls when the phone rings through the car
speakers, and the car resets that setting on every drive. Android stops ringing through the car when two hands-free
devices are connected. So the dongle connects to your phone as a second one that stays silent, and tells Android it
must never take a call. Your calls still go to the car.

### Car-off sleep

Some cars keep the USB port powered after you switch off. If yours does, the dongle turns its radios off after 90
seconds without the car and stops calling your phone. It wakes up when the car asks for Android Auto again.

### Home upload

If a drive starts near home, the dongle joins your home Wi-Fi for a moment before starting its own, and sends the
numbers from recent drives to a Prometheus Pushgateway. It never takes more than 4 seconds, and it stores only a key
derived from your Wi-Fi password. For each drive you get the length, Android Auto drops, calls, peak temperature,
slowest Wi-Fi link, devices on the hotspot and data used. A Grafana dashboard and alert rules are in
[mainline/tools/grafana](mainline/tools/grafana).

The same health numbers are at `http://10.0.0.1/cgi-bin/metrics` in Prometheus format, with no MAC addresses, names
or passwords in them.

### MITM mode

Normally the dongle passes the encrypted Android Auto stream between your car and phone without being able to read
it. MITM mode lets it open the stream, for example to fit more on the car screen by lowering its density (DPI), or to
read the car's sensors for the trip log. It's off by default and needs certificate files that aren't included here.
The car checks the date of its certificate. The dongle keeps it current over your home Wi-Fi, and if the car rejects
one, it goes back to the previous certificate or turns MITM off by itself. It works in my Ford with SYNC 3.

### Trip log

With MITM mode on, the dongle reads the car's own speed, gear, night mode and fuel messages and keeps a summary of
each drive: distance, top and average speed, stops, harsh braking and acceleration, night driving. The summaries go to
your Prometheus Pushgateway with the home upload. It never stores where the car is.

## Install

**Read [the runbook](mainline/stage/r3/RUNBOOK.md) first, and make a full backup of the flash before you change
anything.** The short version:

1. Dump the whole flash (bootloader, environment, kernel, rootfs) and keep it somewhere safe. An SPI clip and a
   Raspberry Pi are your way back if a kernel write gets interrupted.
2. Build the firmware (see below).
3. Prepare the kernel for your unit. The factory bootloader decrypts it with a key made from your unit's own uuid
   (`stage_kernel.py`, in the board folder of the patch).
4. Flash the kernel from a rooted factory system with `stage/install.sh`. If any check fails it puts the factory
   kernel back and doesn't reboot. Root on the factory software comes from ludwig-v's custom firmware.
5. Boot into recovery and flash the rootfs with `stage/r3/flash-r3.sh`. Every copy is checksum-verified, and nothing
   is written without `--go`.
6. Pair your phone with the dongle's Bluetooth name. On the phone, leave "Phone calls" on for it. The dongle uses
   that to wake Android Auto, and your calls still go to the car.

The factory bootloader is signed and never touched. The new kernel goes in through the vendor's own kernel staging.

## Build

You need Docker. I build on Apple silicon (the build image is Debian trixie with an ARM cross compiler).

```sh
git clone https://github.com/milouk/carlinkit-u2ac-mainline && cd carlinkit-u2ac-mainline/mainline

# 1. the upstream recipe plus this project's changes
git clone https://github.com/lvalen91/ocbm ocbm
git -C ocbm checkout "$(awk '{print $2}' OCBM_BASE)"
git -C ocbm apply --whitespace=nowarn ../ocbm-u2ac.patch

# 2. the Broadcom firmware, taken from Carlinkit's own public update image (not shipped here)
sh firmware/fetch-bcm4358.sh

# 3. optional: your SSH public key, built into the image
mkdir -p keys && cp ~/.ssh/id_ed25519.pub keys/authorized_keys

# 4. kernel and rootfs (the first run downloads and builds everything)
sh build-u2ac.sh

# 5. test the image in an emulator (Docker, armv7)
RB_TOP=/build/k7215 sh selftest/run.sh out-7.2.15/nousb/rootfs.img
```

The prebuilt aa-proxy-rs is part of the patch. To rebuild it, run `aa-build/build.sh`. It builds a fixed commit of
upstream's main branch as is. Every fix it needed is merged upstream.

## Testing without a car

`mainline/carsim/run.sh` puts the dongle in a test mode over USB and lets your computer play the car: the Android
Open Accessory handshake (with an optional delay, like a car waiting for the driver), the version exchange, and echo
and bulk transfer tests. `PHONE=1` uses your real phone instead of the built-in fake one. Nothing is written to flash.

## How it works

```
            Bluetooth: Wi-Fi details                         USB: Android Open Accessory
  phone  ─────────────────────────────►  U2AC dongle  ◄──────────────────────────────►  car
         ◄═════════════════════════════►  aa-proxy-rs
            5 GHz Wi-Fi: Android Auto (TCP 5288)
```

1. At start, the dongle shows the USB port an Android phone. A car immediately asks whether it supports Android Auto.
   A computer stays quiet, so it gets a network link over USB instead (`ssh root@192.168.50.2`). Meanwhile Wi-Fi and
   Bluetooth come up.
2. aa-proxy-rs calls your paired phone over Bluetooth and gives it the Wi-Fi name, password and address. The phone
   joins and opens Android Auto on TCP port 5288.
3. The car runs the Android Open Accessory handshake, the dongle switches into accessory mode, and from then on
   aa-proxy-rs passes the encrypted session between car and phone without decrypting it (unless MITM mode is on).

The car never sees the USB network device, so it doesn't complain about an unsupported USB device.

## Under the hood

* The USB side uses only mainline FunctionFS, with no out-of-tree drivers.
* Several aa-proxy-rs fixes from this project are now upstream: more time for cars that ask the driver before
  switching, head units that send no zero-length packets, 16 KiB USB writes for video, the hands-free guard and the
  Bluetooth hand-off finishing in the background (about 2.5 s sooner).
* To start faster, D-Bus comes up at once and the Bluetooth stack is read into memory while the radios load. The relay
  is stored zstd-packed, unpacked to RAM at boot and started before Bluetooth is ready when a car is on the port. The
  flash chip runs at 49.5 MHz instead of 24.75 MHz during boot (within its rating, tested with checksums). Every
  step is timestamped in the logs.
* A watcher restarts hostapd, bluetoothd and D-Bus if they die, restarts the hotspot when the Wi-Fi driver resets a
  crashed chip, and re-binds either chip if it drops off.
* Each drive's logs go into spare flash (`u2ac-aa flightlog`), and a summary is written every minute without erasing
  anything.
* It's hard to brick. Recovery lives inside the kernel image, the dongle falls back to it after repeated failed boots,
  and an SPI clip script covers the rest.

## Hardware

| Part | Details |
|---|---|
| SoC | NXP i.MX6ULL, single Cortex-A7 up to 900 MHz |
| Memory and storage | 128 MB RAM, 16 MB SPI NOR (MX25L12835F) |
| Radio | Broadcom BCM4358 (Wi-Fi 802.11ac 2x2 over SDIO, Bluetooth 4.2 over UART) |
| USB | i.MX6ULL OTG port in device mode (chipidea UDC) |
| Status light | WS2812B RGB LED on GPIO1_IO03 |
| Bootloader | factory U-Boot, HAB-signed |

Other units in this family carry other radios (RTL8822CS/BS, NXP IW416). This build is for the BCM4358 version.

## Repository layout

| Path | What's there |
|---|---|
| `mainline/OCBM_BASE`, `mainline/ocbm-u2ac.patch` | the upstream recipe commit and all changes to it: board support (device tree, kernel patches and config, rootfs overlay, the `u2ac-aa` service, web UI, LED driver) and the build script |
| `mainline/build-u2ac.sh`, `mainline/docker/` | the Docker build |
| `mainline/firmware/fetch-bcm4358.sh` | gets the Broadcom firmware from the vendor's public image |
| `mainline/aa-build/` | aa-proxy-rs build and patch |
| `mainline/carsim/`, `mainline/selftest/` | car simulator and emulated image tests |
| `mainline/stage/r3/` | install scripts and runbook |
| `mainline/rescue/` | SPI clip rescue (forces one recovery boot) |
| `mainline/tools/grafana/` | dashboard and alert rules for the home upload |
| `mainline/audit/` | reviews of the kernel, boot, power, performance and Android Auto software |

## Credits

* [ludwig-v/wireless-carplay-dongle-reverse-engineering](https://github.com/ludwig-v/wireless-carplay-dongle-reverse-engineering)
  for reverse engineering this dongle family, and the firmware mirror the fetch script uses.
* [lvalen91/ocbm](https://github.com/lvalen91/ocbm) `baseline/`, derived from [f-io/LIVI](https://github.com/f-io/LIVI),
  for the mainline kernel and BusyBox recipe this builds on.
* [aa-proxy/aa-proxy-rs](https://github.com/aa-proxy/aa-proxy-rs) and
  [nisargjhaveri/WirelessAndroidAutoDongle](https://github.com/nisargjhaveri/WirelessAndroidAutoDongle) for the
  wireless Android Auto relay and the approach behind it.

## License

GPL-3.0-or-later for this repository's scripts, patches and documentation, unless a file says otherwise (the LED
kernel module is GPL-2.0). Bundled third-party binaries and the firmware policy are listed in
[THIRD_PARTY.md](THIRD_PARTY.md).

Not affiliated with Carlinkit, Google or Broadcom. "Android Auto" is a trademark of Google LLC. Flashing your own
firmware can leave the device unbootable, and you do it at your own risk.
