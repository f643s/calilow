# iphone-mic — iPhone as a ~15 ms USB microphone on Arch

Raw s16le 48 kHz mono PCM from the iPhone mic, over the USB cable via usbmuxd.
No codec, no app store, no daemons.

```
[iPhone app]                         [Arch box]
 mic → AVAudioEngine tap              rx.py reads PCM
     → int16 bytes ──usbmuxd──► 127.0.0.1:22222 → pacat → null sink ─┐
                     (USB only)                                         └→ "iPhone Mic" source
```

## 1. Build the app (GitHub Actions, no Xcode needed)

Push this repo (public = free unlimited macOS runner minutes). The `build`
workflow runs `xcodegen` + `xcodebuild` with signing disabled and uploads
`IphoneMic-unsigned-ipa` (contains `IphoneMic.ipa`). Download it from the run's
artifacts.

- Change the bundle id in `project.yml` (`PRODUCT_BUNDLE_IDENTIFIER`) if you want
  your own.
- `macos-latest` ships Xcode; nothing else to install.

## 2. Install on the phone

Sign + sideload `IphoneMic.ipa` however you normally do (AltStore/SideStore/etc.).

Then, on the phone:

1. Settings → Privacy & Security → **Developer Mode** → On → reboot → confirm
   (only appears after the first developer-signed app is installed).
2. Open **iPhone Mic**, tap **Start**, allow microphone access.
3. Keep the app in the **foreground** (screen stays on while running).

## 3. Connect from Arch

```bash
sudo pacman -S usbmuxd libusbmuxd libimobiledevice alsa-utils python   # once

idevicepair pair                 # tap "Trust" on the phone
iproxy 22222 22222 &             # USB tunnel → 127.0.0.1:22222
```

### PipeWire route (recommended)

```bash
# once per session: a null sink + a source that mirrors its monitor
pactl load-module module-null-sink sink_name=iphone_sink
pactl load-module module-remap-source master=iphone_sink.monitor \
    source_name=iphone_mic source_properties="device.description=iPhone Mic"

# stream
python3 rx.py | pacat --raw --format=s16le --rate=48000 --channels=1 \
    --device=iphone_sink --latency-msec=5
```

Then pick **iPhone Mic** as input in OBS / anything else.

### ALSA loopback route (no pipewire-pulse needed)

```bash
sudo modprobe snd-aloop
python3 rx.py | aplay -t raw -f S16_LE -r 48000 -c 1 -D hw:Loopback,0,0
# apps record from: hw:Loopback,1,0   (check `arecord -l`)
```

If `aplay` reports the device busy, wireplumber has grabbed the loopback card —
use the PipeWire route above instead.

## 4. Latency — the knob that actually matters

Rough budget with the defaults:

```
iOS IO buffer (5 ms)  +  tap 240 frames (5 ms)  +  USB tunnel (~1–2 ms)  +  PipeWire (~2–5 ms)
≈ 15 ms end-to-end
```

**PipeWire's default quantum is 1024 = 21 ms** — bigger than the whole phone
path. Force it smaller while you use the mic:

```bash
pw-metadata -n settings 0 clock.force-quantum 128     # ~2.7 ms
# reset:  pw-metadata -n settings 0 clock.force-quantum 0
```

Tuning knobs are at the top of `ios/IphoneMic.swift`:

| constant | default | notes |
|---|---|---|
| `kIOBufferDuration` | `0.005` | try `0.0023`–`0.003`; iOS clamps to what the hardware supports |
| `kTapFrames` | `240` | 5 ms at 48 k; `120` for 2.5 ms |
| `kPort` | `22222` | must match `iproxy 22222 22222` |

## 5. Reality check

This gives you a fast *source* on the laptop. What the consuming app does with
it is its own business — OBS/local recording can go near the phone's floor;
Zoom/Discord add their own buffering regardless.

First-frame quirk: the first connection always comes up a bit late (audio
engine warm-up). Hit Stop/Start if a client connects before it settles.
