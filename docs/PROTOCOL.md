# HIKMICRO P09 / P09 Ultra — protocol and data formats

Findings from reverse engineering (December 2026), verified on two cameras:
two P09 Ultra units, called camera A and camera B below (model string "P09Ultra", firmware `APP_010012_BUILD_20260828`).
Sources: vendor Android app 1.4.7 (`libHCUSBSDK`, `libMicroDM`, `libifrnuc`, `libMTlib`), camera firmware
images bundled in its assets (P20 RISC-V image, same `uvc_20.c` command code), and live tests.
Implementations: macOS `ThermalViewer/` (USB), iOS `ThermalViewerIOS/` (Lightning accessory).
Temperature conversion is documented separately in `docs/TEMPERATURE.md`.

## 1. Device and transports

| | macOS / Android (USB-C) | iPhone / iPad (Lightning) |
|---|---|---|
| Appears as | UVC camera, USB `2bdf:0183` | MFi accessory "Thermal Imager", manufacturer HIKMICRO, model `P09Ultra` |
| Video | UVC stream, advertised YUY2 100×126 @ 25 fps | in-band on the accessory session (type-1 packets) |
| Commands | UVC extension unit 10 (control transfers) | iAP2 External Accessory protocol `com.hikvision.HikThermalDevice` |
| Login / crypto | none needed | none needed (any app declaring the protocol can open a session) |

iOS does **not** expose the P09 as an `AVCaptureDevice` (`.external` finds nothing); only External Accessory works.
The app must list `com.hikvision.HikThermalDevice` in `UISupportedExternalAccessoryProtocols`.

## 2. Frame format (both transports)

One frame = 25,200 bytes = 100 × 126 little-endian `UInt16` (the "YUY2" label is fake; on macOS request
`kCVPixelFormatType_422YpCbCr8_yuvs` to receive the bytes untouched).

| Rows / columns | Content |
|---|---|
| rows 4–99, columns 2–97 | valid 96×96 image (vendor `DetectorRawLayoutF0Adapter` crop) |
| rows 0–3, columns 0–1 and 98 | discarded |
| column 99 | does not see the scene; used for the FPA (sensor) temperature |
| rows 100–118 (vendor: 100–119) | blind/reference rows (shielded pixels, same column pattern as the image) |
| row 119 | metadata header (`0x1211, 0x3cf0, …`, then slowly drifting sensor values in words 5–7) |
| row 124, word 2 | frame counter |

FPA temperature (vendor `FpaTempCalculator`, sensor type 0):
`T[°C] = (0.269 · mean(raw[r][99] for r = 0,10,…,90) − 1100) / 10 + 25`; tables use `FPT = T · 50`.

The first frame after a stream start can be filler (all words `0x5555`).

## 3. USB command protocol (UVC extension unit)

Hikvision HCUSBSDK "UVC 2.0" protocol. Extension unit 10, interface 0: `wIndex = 0x0A00`, `wValue = selector << 8`.

| Request | bmRequestType / bRequest |
|---|---|
| GET_LEN | `A1 / 85` |
| GET_CUR | `A1 / 81` |
| SET_CUR | `21 / 01` |

Selectors: 4 = protocol version (GET returns `"2.0"`), 5 = command select, 6 = status, others = command class.

A command is (class, sub-function):
1. Select it: SET_CUR selector 5 with `[class, sub, 1, 0]`.
2. GET_LEN / GET_CUR or SET_CUR on selector `class` (length from GET_LEN).
3. Status: GET_CUR selector 6, byte 0: `0` OK, `1` busy, `0x10` unsupported.

HCUSBSDK command IDs map onto (class, sub): e.g. 2011 device info = (1, 1), 2038/2039 thermal stream
parameters = (3, 5), stream start/stop = (3, 0x14), file transfer = (0x1A, 1/2), ACK 510 = (2, 0x34).
The SDK's internal 11-byte header is an 8-byte setup packet + class + flag (`00`/`88`) + sub.

### 3.1 Factory file download (class 0x1A)
1. Select `[1A 01]`; SET `[01 02 00 00 00]` (length = GET_LEN, usually 5).
2. SET 13 bytes `[02 01 00 00 00 TT 01 00 00 00 00 00 00]`, `TT` = file type.
3. Status must be 0.
4. Select `[1A 02]`; GET → `[u8][u32 LE size]`.
5. Repeat GET → `[u8][u32 LE seq][data…]` until `size` bytes have arrived (USB chunks ≈ 512 − 5 bytes).

| Type | Size | Content |
|---|---|---|
| 04 | 4,096 | bad-pixel map (all `0xFF` on tested units) |
| 05 | — | vignetting template: **unsupported** (`0x10`); vendor's built-in fallback resource is all `0xFF`, i.e. no-op |
| 06 | 28,512 | (see TEMPERATURE.md) |
| 07 | 4,032 | base header table (same layout as the background file's gear table) |
| 08 | 44,544 | 9-byte header + one B table (96×116 u16, 4× raw scale) |
| 09 | 44,544 | 9-byte header + ΔB / alpha (s16, mostly a vertical gradient) |
| 0a | 1,200 | f64 polynomials ("non-stationary" correction) |
| 0b | 18,432 | **K gain**, 96×96 u16 Q15 (1.0 = 32768); flattens corner/centre response |
| 0c | 48 | small parameter block |
| 0d | 65,504 | directory |

### 3.1a Thermometry calibration (command 2054 = class 3, sub 0x0E)
Not a file type: select `[03 0E 01 00]`, then GET selector 3 → `[01][u32 LE size]` (14,404), then repeated GETs
→ `[02][u32 LE seq][data]`. Content starts with `TMMODULE`; the MT calibration struct is at offset 0x44.
Over Lightning: repeated GET `10 03 0E 01 …`. Per-camera; see `docs/TEMPERATURE.md`.

### 3.2 Stream type (command 2039 = class 3, sub 5)
SET `[01, TT, 0…]` (length from GET_LEN, 20). `TT = 0x16`: at **every** stream start the camera first sends its
background file in-band (below). `TT = 0x15`: normal stream. A GET always reads back `0x16`. The setting persists
across reconnects. The ACK command 510 (`[02 34]`, SET `[01 12 …]` then 17 bytes) does not stop the resends —
switch back to `0x15` instead.

### 3.3 Background file ("Stream22", in-band)
Sent as 159 packets, each in place of one image frame (on macOS keep `alwaysDiscardsLateVideoFrames = false`,
or packets are dropped). Packet: `'ELIF'` (bytes `45 4C 49 46`), u32 guid `0x01010000`, u16 seq (1-based),
u16 count (159), u32 payload length, payload. Concatenated: 3,997,696 bytes.

- `0x0000–0xFFFF`: table area; one 0x800-byte table per measurement range ("gear") at `(gear − 1) · 0x800`
  (gear 1 identical to file type 07). Gear 1 has 20 entries, gear 2 has 9.
- Entry at `0x20 + 32·i`: `u8 base, alpha, platform, ooc; s16 baseTemp, t1, t2, t3; u32 baseAddr, alphaAddr, oocAddr; u16 tempDiff`.
  `baseTemp` is in °C × 50 (FPT units). The list ends at an entry starting with `0xFF` or all zero.
- Data for address `A` is at file offset `0x10000 + A − 0xE0000 + 9` (each block has a 9-byte header).
  B tables: 96 × 116 u16 (96 image rows + 20 blind rows), 4× raw scale.

## 4. Lightning / iOS accessory protocol

Same command set as USB, carried over the External Accessory byte streams.

**Phone → camera:** 16-byte header + payload.

| Byte | Meaning |
|---|---|
| 0 | `0x10` (header length; the firmware reads the payload at `buf + buf[0]`) |
| 1 | selector / class (replaces the USB "select" step) |
| 2 | sub-function |
| 3 | `1` = GET, `2` = SET |
| 4–11 | zero |
| 12–15 | u32 LE payload length |

A SET produces no reply: read its result with a GET on selector 6 (`10 06 00 01 …`; reply byte 0 = status).
Long payloads can be split with a 5-byte prefix `[02, u32 LE seq]` (SDK `ProtocolStrategyIOS::WriteDataStrategy`),
but the stream-start command only works **without** it.

**Camera → phone:** `15 24 15 24 0a <type> <u32 LE length>` + `length` bytes.
- type 1: one raw frame (25,200 bytes, layout as in §2). ELIF packets arrive the same way.
- type 2: GET reply = the 16-byte request header echoed (bytes 8–11 and 12–15 = reply length), then the data.

Verified commands:

| Purpose | Bytes |
|---|---|
| Protocol version | `10 04 00 01` + 12 × `00` → `"2.0"` (only the first query after reset; later ones can be empty) |
| Device info | `10 01 01 01` + 12 × `00` → 488 bytes, contains `APP_010012_BUILD_20260828` |
| Start stream | `10 03 14 02 00 00 00 00 00 00 00 00 01 00 00 00` + `01` (stop: payload `00`) |
| Stream type 0x16 / 0x15 | `10 03 05 02 … 14 00 00 00` + `01 16` + 18 × `00` |
| File download | as §3.1 with class 0x1A: SET `1A/01` [01 02 00 00 00]; SET `1A/01` 13 bytes; GET 6; GET `1A/02` → `[u8][u32 size]`; repeated GET `1A/02` → `[u8][u32 seq][481 bytes]` |

Notes: frames flow at 25 fps (~630 kB/s); keep reading the input stream continuously. Apps signed with a free
Apple developer account can open the session. The camera must be powered through the adapter (a Lightning-to-USB 3
adapter with a charging port helps).

## 5. Image correction

### 5.1 Factory (shutterless) correction — vendor `NUC_SHUTLESS_Process`
For the 96 × 116 area (image + blind rows):
1. `r = 4·raw − B`, B = offset table for the current temperature (see 5.2).
2. `G` = robust mean of the blind rows (per-column median, then mean of values within ±120 of it; then the same over columns).
3. `colRef[c]` = blind-row column profile minus G.
4. `out = 5000 + ((r − G) · K − colRef) / 4`, K = gain (file 0x0B).
5. Column-stripe filter (vendor `NUC_FPN_CalCalibrationCoef`): per pixel, an edge-preserving weighted mean of
   8 row neighbours (±4, mirror padding, weights `1 << {5,4,4,3,3,2,2,1,0}[min(|d|>>2, 8)]`, centre 32);
   if `Σ|d| ≤ 9·15` the residual counts. Residuals are averaged per column in 4 horizontal bands and subtracted.
6. The alpha (ΔB) term did not improve results in tests.

### 5.2 Choosing the offset table (our improvement)
The vendor picks the highest base with `baseTemp ≤ FPT`. On S/N …898199 that fits poorly: the best-fitting table is
labelled ≈ 1 °C while the sensor reads ≈ 40 °C (covered-lens noise 17.8 counts). ThermalViewer instead:
- every 2 s, searches a fractional base index `x` (blend of two neighbouring tables) minimising the median
  `|pixel − mean of 4 neighbours|` of `(4·raw − B(x))·K/4` with per-column medians removed (coarse 0.5 steps,
  then 0.1), smoothed over time;
- uses `B = B(x_best) + box3×3(B(x_fpa) − B(x_best))`: fine pattern from the best fit, large-scale shape from
  the FPA-matched table.
Result on covered lens: …898199 17.8 → 10.7 counts; …604348 9.4 → 8.9.

### 5.3 Optional lens-cover calibration (one-point NUC)
(Its level is shifted every frame to the factory correction's robust mean, so °C stays on the calibrated scale.)

50 frames with a uniform cover: per-pixel reference; bad pixels from temporal noise (> 4× or < 0.15× median);
blind-row column means. Live: `(raw − ref − g)·K + level`, with `g` = global blind-row drift (per-column drift on
raw counts adds stripes, because blind rows respond ~2× as strongly). Covered-lens noise ≈ 1.4 counts.

## 6. Android notes
- The vendor app's UI is Flutter (`libapp.so`); its Java layer is packed with `libDexHelper.so`.
- HCUSBSDK resolves all libusb/libuvc symbols at runtime by name; the iOS transport code
  (`ProtocolStrategyIOS`) is compiled into the Android library but never instantiated.
