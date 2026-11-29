# Contributing

Thanks for looking. This is a small hobby project, so keep expectations modest
and patches focused.

## Before you start

* **Hardware matters.** Anything touching camera communication was verified
  only on a FUJIFILM X-M5 (USB-C). If you report behaviour on another body,
  please include: body model, firmware version, USB mode, and the relevant
  protocol log excerpt.
* **No vendor trademarks.** Don't add vendor logos, icons or brand artwork.
  The app ships none; the watermark "brand" layout expects the user to
  provide their own image.

## Building

```bash
open FujiLive.xcodeproj
```

0. Requires **Xcode 27 or newer** — the project uses iOS 27 SDK signatures
   (`requestOpenSession()` is imported as `async throws`).
1. Select the `FujiLive` target → Signing & Capabilities → *Automatically
   manage signing*, choose your own team.
2. Change `PRODUCT_BUNDLE_IDENTIFIER` (`com.livetether.app`) to something
   unique if it conflicts.
3. Real device recommended for anything camera-related. The simulator cannot
   reach a camera or write paired Live Photo resources.

## Tests

```bash
xcodebuild test -project FujiLive.xcodeproj -scheme FujiLive \
  -destination 'platform=iOS Simulator,name=iPhone 17'
```

72 tests, no fixtures needed — test videos and PTP datasets are generated in
code. CI runs the same command on every PR.

## Where help is most useful

* Reports of the in-camera RAW conversion working (or failing) on other
  bodies: X-T5, X-T50, X100VI, X-S20, X-H2…
* Whether compressed RAW (lossless/lossy) can still be converted on your body.
* Diagnosing "ImageCaptureCore can't see the camera" cases.
* Localisation: English and Simplified Chinese ship today; adding a language is one column in `FujiLive/Localizable.xcstrings`.

## Style

* Comments explain *why*, not *what*. Keep the existing tone.
* Prefer a small pure function + a unit test over clever inline logic.
* Don't add third-party dependencies; the project intentionally has none.
