# Security & privacy

## What this app does with your data

* **No network.** There is no `URLSession` usage, no analytics SDK, no account
  system. The only networking code is local: Wi-Fi PTP-IP to a camera hotspot
  on your own LAN.
* **No uploads.** Photos and RAW files never leave the device.
* **Photo library.** The app only *adds* to the library. It never reads or
  deletes existing photos. Importing RAW from the library uses a read-only
  request scoped to the items you pick.
* **Local cache.** RAW archiving keeps the most recent 40 files inside the app
  sandbox. Settings → Storage can clear it.

## Reporting a problem

Open an issue describing the impact. If you believe there is a way for this
app to leak data off the device, please say so explicitly in the issue title.
