# LiveTether

![CI](https://github.com/mimehl/livetether/actions/workflows/ci.yml/badge.svg)
![License](https://img.shields.io/badge/license-MIT-blue)
![Platform](https://img.shields.io/badge/iOS-17%2B-black)

**Talk to a Fujifilm X-series camera over USB-C from an iPhone — and turn what you shoot into Live Photos, without an account or a network connection.**

English | [中文](README.zh.md)

![LiveTether screens](docs/images/screens.png)

---

This is an independent, non-official app. It is not affiliated with, endorsed by, or sponsored by FUJIFILM Corporation. "FUJIFILM" and camera model names are used only descriptively, to say which cameras this software can talk to. See [NOTICE](NOTICE).

## Why this exists

Straight out of camera is the whole point of shooting Fujifilm: pick a simulation, press the shutter, the colour is already right. That advantage quietly collapses once the phone becomes your camera roll:

* **Tethering to an iPhone is wireless only.** No wired option exists at all.
* **Changing the simulation afterwards needs a computer.** X RAW Studio works by handing the RAF back to the body so the camera's own processor renders it — and that is macOS/Windows only.

LiveTether closes both gaps over a plain USB-C cable, on-device: no account, no cloud, no analytics, no network permission needed.

* **Tethering keeps the camera's own JPEG.** Press the shutter and the file the camera rendered lands in the Photos app — no re-encode and no "phone processing", because there is nothing to process.
* **Late simulation changes are still rendered by the camera.** The app uploads the RAF back to the body, patches four bytes of its conversion profile, and lets the X-Processor render. No filter, no parameter guessing.
* **Live Photos and watermarks exist for sharing.** They are conveniences on top of the above, not the reason the app exists.

## What it does

### 1. USB-C tethering → the camera's own JPEG lands in the library

* Set the body to **USB TETHER SHOOTING AUTO**, plug it in, press the shutter — the file is pulled over USB and saved to the photo library as-is.
* It polls the card every 1.5 s instead of waiting for the body to announce a new object, so it also works on bodies that stay quiet.
* Reconnects by itself after a camera sleep or a replug (staged retries at 1.5 / 4 / 8 / 12 s).
* Optional: keep a copy of the RAF too, so the shot can be re-simulated later.

### 2. In-camera RAW film simulation, on iOS

Shoot RAW, decide the look later — rendered by the camera itself, not approximated with a filter.

```
0x900C SendObjectInfo   ObjectInfo { format: 0xF802, name: "FUP_FILE.dat" }
0x900D SendObject2      the RAF bytes (~55 MB, ≈1.5 s)
0x1015 GetDevicePropValue 0xD185   → 629-byte conversion profile
        patch exactly 4 bytes: FilmSimulation at 0x201 + 7*4
0x1016 SetDevicePropValue 0xD185   → write back
0x1016 SetDevicePropValue 0xD183   → 1 = full size, 0 = 640×480 thumbnail
0x1007 GetObjectHandles  →  0x1009 GetObject  →  JPEG
```

![PTP sequence](docs/images/ptp-flow.png)

Because only the simulation cell is touched, the rest of the recipe (dynamic range, tone curve, white balance shift, grain, Color Chrome) stays exactly as shot.

Measured on an X-M5: ~1.5 s upload + ~0.7 s render per frame. Re-rendering the *same* simulation reproduces the camera's own embedded JPEG to within a mean absolute difference of **0.32/255**.

The preview is also rendered by the camera (thumbnail mode), so what you see while switching simulations is what gets saved.

### 3. For sharing: Live Photos and watermarks

* **Stills can become Live Photos.** Fujifilm bodies do not record Live Photos, so the app synthesises the motion (a 2-second camera move from the still) and says so in its own UI. Both files get the same UUID — `MakerApple[17]` on the still, `com.apple.quicktime.content.identifier` on the movie — and are submitted as `.photo` + `.pairedVideo`.
* **Videos are different:** the motion is real footage. Trim 2–3 s and the export gets a `still-image-time` metadata track, so long-press playback freezes on the frame you picked.
* **Watermark layouts** for posting, drawn in the final colour space before the single encode.

## Screens

![Walkthrough](docs/images/walkthrough.gif)

| Screen | What it is |
|---|---|
| Capture | Transport (USB/Wi-Fi), shot mode (Live Photo / developed / original), auto-import when the camera shutter is pressed |
| Library · Camera card | Select files on the card and import them as-is |
| Library · Video → Live | Auto (preset) or manual trimming into a Live Photo |
| Library · RAW | RAF list, camera-rendered preview, single or batch simulation switch |
| Settings | Presets, watermark, video defaults, diagnostics, storage |

## Technical notes

* **USB transport** uses Apple's public `ImageCaptureCore` (`ICDeviceBrowser`, `requestSendPTPCommand`). No private API, no kernel extension, no MFi accessory requirement.
* **PTP** containers and datasets are parsed by hand (`Core/PTPTether.swift`); two `AUINT16` length conventions are supported because the body does not follow ISO 15740 literally.
* **Session hygiene matters**: an interrupted ImageCaptureCore session leaves the camera holding an open session, after which it is invisible until you unplug it. Every failure path closes the session explicitly.
* **Live Photo pairing** writes the UUID pair and, for video-sourced Live Photos, a timed metadata track (`mdta/com.apple.quicktime.still-image-time`) written by re-muxing with `AVAssetReader`/`AVAssetWriter` — passthrough, no re-encode.
* **Reconnect**: a single long-lived `ICDeviceBrowser` plus staged retries (1.5/4/8/12 s) so a sleeping or replugged camera comes back without manual intervention.
* **No dependencies**: no SwiftPM packages, no CocoaPods, no binary frameworks.

## Requirements

* iPhone with USB-C (15 / 16 / 17 series), iOS 17+
* Xcode 27+ to build (the project uses iOS 27 SDK signatures)
* A Fujifilm X-series body with **USB RAW CONV./BACKUP RESTORE** mode for the film-simulation feature, and **USB TETHER SHOOTING AUTO** or **USB CARD READER** for the rest
* A **data** cable (charge-only cables expose no PTP interface — this trips people up constantly)

## Build

```bash
open FujiLive.xcodeproj
```

1. Select the `FujiLive` target → Signing & Capabilities → *Automatically manage signing*, pick your team. A free Apple ID works.
2. If `com.livetether.app` conflicts, change `PRODUCT_BUNDLE_IDENTIFIER`.

   > Provisioning note: a brand-new bundle id needs Xcode to register an App ID
   > with your account. If command-line builds fail with *"No profiles for
   > 'com.livetether.app' were found"*, open the project in Xcode once (or build
   > with `PRODUCT_BUNDLE_IDENTIFIER=com.yourname.livetether` on the command line)
   > so the profile can be created.

3. Plug in a device and run. **A real device is required** — the simulator has no camera link and cannot write paired Live Photo resources.

Test suite:

```bash
xcodebuild test -project FujiLive.xcodeproj -scheme FujiLive \
  -destination 'platform=iOS Simulator,name=iPhone 17'
```

72 tests, ~2 s. No fixture files: test videos and PTP datasets are generated in code.

## Compatibility

| Body | Tethering / Live Photo | In-camera simulation switch |
|---|---|---|
| X-M5 (fw 1.30) | verified | verified |
| other X-Trans bodies | expected to work, untested | expected to work, untested |

Reports for other bodies are the most useful contribution this project can receive. Please include body, firmware, USB mode, and the protocol log.

## Known limitations

* The synthesised "motion" in a Live Photo is a camera move, not recorded reality.
* The camera only converts **RAF files it shot itself**; a foreign RAF is rejected with PTP error `0x2002`. The app checks the body model first to avoid uploading 55 MB for nothing.
* USB modes are mutually exclusive: tethered shooting, card reading, and RAW conversion cannot be active at the same time. You switch modes on the camera.
* Conversion depends on undocumented vendor behaviour verified on one body/firmware. **A firmware update can break it.**
* RAW conversion is power hungry; the camera disables power saving in that mode. Batch conversion warns below 25% battery.
* UI is Chinese only for now.

## Languages

English and Simplified Chinese (简体中文). The UI ships as a String Catalog ([`FujiLive/Localizable.xcstrings`](FujiLive/Localizable.xcstrings), 786 entries — 203 of them carry `%@` / `%lld` format specifiers) with Chinese as the source language.

| English | 中文 |
|---|---|
| ![en](docs/images/en/raw.png) | ![zh](docs/images/en/raw-zh.png) |

Adding a language means adding one column in the catalog — no code changes. Two notes if you do:

* Strings that come back as `String` (enum titles, error descriptions, toast text) are wrapped in `String(localized:)`; SwiftUI `Text("…")` literals are picked up automatically because the Chinese text is the key.
* Interpolated strings become format keys — `String(localized: "第 \(n) 张")` looks up `"第 %lld 张"`. Swift picks the specifier from the argument type (`%@` for String, `%lld` for Int, `%lf` for Double), so translations must preserve the specifiers exactly.
* 11 messages with nested expressions (e.g. `\(ids.joined(separator: ", "))`) are deliberately left as plain interpolations — a format key cannot represent them — so they stay Chinese.

## Privacy

No network, no account, no telemetry. The app only *adds* to the photo library — it never reads or deletes existing photos. RAW archiving keeps the most recent 40 files inside the app sandbox; Settings → Storage can clear it at any time. See [SECURITY.md](SECURITY.md).

## License

MIT — see [LICENSE](LICENSE). Third-party provenance and protocol sources are listed in [NOTICE](NOTICE).

## Recording a real demo (2 minutes, needs the camera)

The GIF above is the simulator UI. The part that needs hardware — plugging the camera in and watching the simulation change — has to be filmed on a device. A storyboard that works well:

| Shot | Length | What to show |
|---|---|---|
| 1 | 3 s | Camera USB mode set to `USB TETHER SHOOTING AUTO`, cable plugged into the iPhone |
| 2 | 4 s | App → Capture, tap Connect; camera appears as connected |
| 3 | 5 s | Press the shutter **on the camera**; the photo appears in the app card, then open Photos and **long-press** it — motion plays |
| 4 | 6 s | Switch camera USB mode to `USB RAW CONV./BACKUP RESTORE`, replug; Library → RAW, pick the RAF, swipe simulations: each one previews in ~0.4 s |
| 5 | 5 s | Tap Save; show the full-size result in Photos, compare with the embedded JPEG |
| 6 | 3 s | Settings → Storage: show the local footprint and "clear cache" |

Screen-record on iPhone (Control Center) and trim; 25–30 s total is enough. Keep the camera menu visible in shot 1 — that is the step people get wrong.

## Contributing

See [CONTRIBUTING.md](CONTRIBUTING.md). Most valuable: compatibility reports from bodies other than the X-M5.

---

If this solves a problem you have, a star helps other Fujifilm shooters find it — GitHub search is the only way most people discover projects like this.
