# Thermal Viewer

Unofficial macOS and iOS apps for the **HIKMICRO P09 / P09 Ultra** USB thermal camera.

Thermal Viewer is an independent project. It is not affiliated with, endorsed by or supported by
HIKMICRO or Hikvision. "HIKMICRO" and "P09" are trademarks of their owners and are used here only to
say which hardware the apps work with. The apps were written from scratch, using a protocol and data
format worked out for interoperability (see [docs/](docs/)). The repository contains no vendor binaries, source files or calibration data.
Each camera's factory calibration is read from the camera at runtime.

## Features

| | macOS (USB-C) | iOS / iPadOS (Lightning–USB adapter) |
|---|---|---|
| Live image (96×96, about 25 fps), 10 palettes | ✓ | ✓ |
| Factory calibration read from the camera; optional lens-cover calibration | ✓ | ✓ |
| Stripe and fixed-pattern removal, ×2 or ×4 upscaling, equalised colour distribution | ✓ | ✓ |
| Temperatures in °C or °F (emissivity, reflected temperature, ambient temperature, distance, humidity, correction offset) | ✓ | ✓ |
| Hottest, coldest and centre markers; spot, point, line and box measurements (min/max/avg) | ✓ | ✓ |
| Highlight a temperature band; high and low temperature alarms | ✓ | ✓ |
| Snapshots with raw data, recordings, gallery, PDF report, MP4 export | ✓ | ✓ |
| Phone camera: picture in picture, fusion, edge overlay, alignment calibration | – | ✓ |
| Floating window over other apps (system Picture in Picture) | – | ✓ |
| High temperature range (100…650 °C), automatic or manual | ✓ | ✓ |
| AI agents over MCP: read temperatures, set warnings, get notified ([docs/AI_AGENTS.md](docs/AI_AGENTS.md)) | – | ✓ |

## Layout

- `ThermalViewer/`: the macOS app (Swift package).
  - USB access through the UVC extension unit is in `Sources/P09USB`, written in C on IOKit.
  - Most of the Swift sources are shared with the iOS app.
- `ThermalViewerIOS/`: the iOS app (XcodeGen project). It talks to the camera as an External
  Accessory over the Lightning adapter.
- `docs/PROTOCOL.md`: the camera protocol: frame layout, USB and accessory commands, files and calibration.
- `docs/TEMPERATURE.md`: how image counts become temperatures.
- `docs/AI_AGENTS.md`: the MCP server for AI agents (tools, warnings, notifications, webhooks).
- `tools/thermal_mcp_bridge.py`: stdio bridge to the app's MCP server, for local-only MCP clients and Claude Code
  channels.

## Building

You need Xcode 16 or later. For iOS you also need [XcodeGen](https://github.com/yonaskolb/XcodeGen).

### macOS

```sh
cd ThermalViewer
./build_app.sh          # builds ThermalViewer.app (ad-hoc signed)
open ThermalViewer.app
```

Plug in the camera and allow camera access when macOS asks.

### iOS / iPadOS

```sh
cd ThermalViewerIOS
DEVELOPMENT_TEAM=<your Apple team ID> DEVICE=<device UDID> ./install.sh
```

- The team ID is in Xcode > Settings > Accounts.
- To find a device's UDID, run `xcrun devicectl list devices`.
- A free Apple developer account works, but its signing expires after 7 days; run the script again
  to renew it.

The camera connects as an MFi accessory, so the app cannot be distributed through the App Store
without the accessory maker's approval. You have to build it yourself.

## Status

This is a personal project, provided as is, with no warranty. Temperature readings follow the vendor's
radiometric model as described in `docs/TEMPERATURE.md`. They have only been compared
with the vendor app on a few cameras. Don't rely on them for safety-critical or professional
measurements.

## License

No license is granted: all rights reserved. You may read the code and documentation, but may not
reuse or redistribute them without permission.
