# P09 radiometry: from image counts to °C

This document covers how the vendor stack turns the corrected image ("Y16") into temperatures.
The Swift implementation is `ThermalViewer/Sources/ThermalViewer/Radiometry.swift`; the numbers below were
checked against a separate Python reference implementation (not included).

Each statement carries a tag:
- **[D]** read from a decompile, with the function and address given.
- **[M]** measured or checked on camera A.
- **[A]** an assumption that has not been verified.

Addresses are Ghidra addresses: the file virtual address + 0x100000.

## 1. Where the calibration lives

The counts→temperature curve is **not** in the NUC files 04–0d. It is a separate
**thermometry calibration file ("TMMODULE")**.

The vendor reads it with HCUSBSDK command **2054 `USB_GET_THERMOMETRY_CALIBRATION_FILE`**:
- `CUsbCommandConfig<2054,void,tagUSB_THERMOMETRY_CALIBRATION_FILE>::Excute` @003b60c0 calls
  `DoUvcDoubleGetExcuteImpl(0x300, sub 0x0E)`.
- Caller: libMicroDM `UVCworkClient::getCabilFile` @002ce150, output buffer 0x3800.

On the wire, it uses the same XU scheme as file download sub 0x1A **[M]**:

1. Select: SET_CUR sel 5 `[03 0E 01 00]`.
2. GET_LEN sel 3 returns 5. GET_CUR sel 3 (5 bytes) returns `[01][u32 size]`.
   On camera A the size is 0x3844 = 14404.
3. Repeat GET_CUR sel 3 (GET_LEN = 512 bytes). Each reply is `[02][u32 seq][507 data bytes]`.
   Concatenate the data until `size` bytes are collected.

The download works while AVFoundation streams (see `p09_read_thermometry` in `ThermalViewer/Sources/P09USB`).

### File layout (all little-endian)

| file off | content |
|---|---|
| 0x00 | `"TMMODULE"` plus zero padding (0x40 bytes) |
| 0x40 | u32 0x3800 (struct size) |
| 0x44 | **struct C (0x3800 bytes)**, passed to `MT_SetConfig(h, 6, C, 0x3800)`. See `MT_SetCalibParam` @0010b270. Versions ≥ 0x402 are memcpy'd as-is. |

Offsets below are offsets into C. The struct is indexed `[lens][gear][sub]`:
- lens = `h+1` = 0.
- gear = `h+0xF9`: 0 = low range, 1 = high range.
- sub = `h+0xF8` = 1. On this unit only sub 1 is populated; it comes from addline word 5.

Notation: `i5 = 5·gear+sub`, `i9 = 0x2D·gear+9·sub`, `i17 = 0x55·gear+0x11·sub`, `i8 = 0x28·gear+8·sub`.
All index arithmetic multiplies by 4.

| C offset | type | meaning (name from debug printf) | camera A, gear 0 / gear 1 |
|---|---|---|---|
| 0x00 | u32 | version | 0x404 |
| 0x08 | u32 | calib/device type (must equal MT key 0xF) | 0x57 |
| 0x10 | char[32] | model | "HM-TJ10-1AAY1F" |
| 0x50+4g | f32 | blackbody temperature lower clamp | −40 / −40 |
| 0x64+4g | f32 | blackbody temperature upper clamp | 180 / 800 |
| 0x26C+4·i5 | f32 | calibration FPA ("base") temperature | 22.96 / 22.84 |
| 0x460+4·i5 | f32 | calibration optics temperature | 18 / 18 |
| 0x654+4·i17 | f32 ×4 | **R, B, O, F** (Planck curve) | 157861, 1341.47, 3668.17, 3.678 / 41497.7, 1615.09, 2321.44, 2.1066 |
| 0xCF8+4·i9 | f32 ×2 | calibration offset k0, gain k1 (`pCalibCoeff[0]`, `[1]`) | −170.14, 1.02518 / 65.0, 0.98158 |
| 0x1E8C+4·i8 | f32 ×6 | cavity k0, HEP threshold t, HEP c0, c1, cavity k1, zero-set coefficient | 0.95894, 3.5, 30, 0, −0.00154933, 0 / 1.07974, 3.5, 5, 0, −0.00418038, 0 |
| 0x21AC+0xA0·lens+0x20g | f32 ×3 | atmosphere: distance factor, CO2 coefficient, lens offset (m) | 1, 2200, 0.6 / 1, 2800, 0.6 |
| 0x24CC+4·i8 | f32 ×4 | responsivity vs FPA temperature p0..p3 | −61.397, 2889.9, 0.0013976, −0.0030218 / −66.13, 3992.1, −6.87e−5, −0.17708 |
| 0x27EC, 0x27F0 | f32 | addline temperature scale and offset | 0.02, 0 |
| 0x27F4 | f32 | optics transmittance at calibration | 1 |
| 0x2898..0x28B0 | f32 ×7 | rise-temperature predictor: max, slope1, slope2, –, rise1, rise2, rise3 | 5, 0.2, 0.1, 0.001, 2, 3, 4.2 |
| 0x2D24, 0x3680.., 0x3754.., 0x3784/88 | f32 | distance-coefficient, distance-compensation and λ1/λ2 options | all 0 (unused) |
| 0x37B0 | char[] | "P09Ultra20260918AACH" + serial | |

The other downloadable files do not hold the radiometric curve:
- 0a: f64 polynomials for `NUC_NonStbComp_Process`.
- 06: 4 KB of 0xFF, then a u16 table.
- 0c (48 B) and 0d (directory) are unknown.

None of these is used by `MT_Gray2Temp`. **[D]**

## 2. What gray MT consumes

The input is the NUC output image, the "Y16" of `NUC_SHUTLESS_Process` (libifrnuc @0012e3ec). Per pixel:

```
Y16 = nucOffset + ((4·raw − B − ΔB·dFPA − 4·mCompRef) · K) >> 17      (K Q15; clamp to 0..0x3FFF)
```

- `nucOffset` = `h+0xDE` = **5000** (`IFR_NUC_InitSpec` @0011a174). It is changed only by
  IFR_NUC param 0x10 or the NUC params.
- `NUC_NonStbComp_Process` (`h+0x299`) adds a drift term to `nucOffset`. **[A]** not modelled: it is
  unclear whether the term is enabled on the P09.
- `mCompRef` is the mean of the blind reference rows, which equals our G/4.

ThermalViewer's factory output `out = 5000 + ((4raw − B − G)·K − colRef)/4` is the same quantity.
Our version omits the ΔB·dFPA term and the NonStb term **[D, partly A]**.

Use the **pre-AGC float image** (before destriping and EMA; destriping is offset-neutral).

**Sensitivity:** about 26 Y16 counts per K near 25 °C, so 1 count ≈ 0.04 K.

## 3. Per-frame state (MT_CalcRealRespnsCoeff @00113f6c, MT_CalcBaseGray @00110cc4)

Inputs:
- `Tf`: FPA temperature in °C, addline word 1 × 0.02.
  We use `Tf = (0.269·mean(raw col 99, rows 0,10..90) − 1100)/10 + 25` from FpaTempCalculator
  **[A]**: not proven to be what the vendor writes into the MT addline.
- `rise` = clamp(Tf − Tatm, 2, 5) (`MT_SetADDL2Param` @00114f6c).

Below, `x/y` means gear-dependent constants from the table above.

```
dx   = (Tf − Tcal)/1e4                                   (Tcal = C[0x26C+4·i5]; branch for type 0x57)
r1   = 1 + p0·dx + p1·dx²                                (must be in [0.01, 5])
r2   = p2·dx + p3·dx²                                    (≈1e−6, effectively 0)
Rc   = k1·R ;  Oc = k1·O + k0                            (calibrated curve in Y16 units)
calibBase = (int)( Oc + Rc/(exp(B/(Tcal+273.15)) − F) )  (camera A gear 0: 5406)
R' = Rc·τopt/τopt_cal ;  O' = (Oc − calibBase)·τopt/τopt_cal          (τopt = 1 by default)
gCav = (float)(int)( R'/(exp(B/(Tf+273.15)) − F) + O' )
dCav = (int)( r1·gCav + r2·gCav² )
base = (int)( calibBase − (cavK0 + (Tf − Tcal)·cavK1)·dCav )
calibRise = Tcal − Topt_cal          (4.96)
hep  = see below; base −= (int)clamp(hep, −1000, 1000)
base += optDiff − lensDiff − zeroSet − thermalShock          (all 0 on the P09 with τopt = 1)
```

HEP term (version < 0x405):
- If calibRise > t:
  - rise ≤ t: `hep = (rise−t)·c0 + (t−calibRise)·c1`.
  - Otherwise: `hep = (rise−calibRise)·c1`.
- If calibRise ≤ t:
  - rise ≤ t: `hep = (rise−calibRise)·c0`.
  - Otherwise: `hep = (t−calibRise)·c0 + (rise−t)·c1`.

On camera A the HEP term is 0 whenever rise ≥ 3.5.

Optics compensation (`MT_CompensateOutOpt` @00110ac0) applies only for external optics with τopt < 1:
```
Tcal_eff = (Topt_cal⁴(1−τc) + τc·Tcal⁴)^¼
Tcur_eff = (Tcal⁴·τopt + Topt⁴(1−τopt))^¼          (temperatures in K)
optDiff  = (int)(G'(Tcur_eff) − G'(Tcal_eff)) / τopt, then r1·x + r2·x²
G'(T) = (int)(R'/(e^{B/T} − F) + O')
```

## 4. Pixel → blackbody temperature (MT_Gray2Temp @001135b8)

```
d  = Y16 − base
g  = (int)( r2 ≠ 0 ? (sqrt(4·r2·d + r1²) − r1)/(2·r2) : d/r1 )
if g ≤ O' → invalid
Tbb = B / ln( F + R'/(g − O') ) − 273.15            (versions < 0x403 use 1 + R'/(g−O'))
Tbb = clamp(Tbb, C[0x50+4g], C[0x64+4g])             (error code set when clamped)
```

The final distance-compensation step is skipped because C[0x3758..] = 0.

## 5. Atmosphere (MT_SetAtmTrsmit @0010a324 → MT_CalcAtmTrsmit @0010fd48)

The env struct is at `h+0xD0`: `[Tatm °C, RH (0..1), dist km, alt, vis]`. Defaults from
`MT_SetDefaultParam` @0010a068:
- Tatm = 20
- RH = 0.6
- distance = 0.01 km
- alt = 0.03
- vis = 10000

Calibration vector `a = C[0x21AC+0x20g..]` = [1, co2, 0.6]:

```
d    = dist_km − 0.001·a[2] ;  dd = d·a[0] ;  ad = |dd| ;  cx = min(|d·a[1]|, 200)
w    = 4.7773213 + 0.34115455T + 0.009551351T² + 1.6431521e−4T³ + 2.4755598e−6T⁴  (T = Tatm)
eH2O = exp(−0.015912805 · w · RH · exp(−0.0654·alt) · ad)
(s,c): first i with cx ≤ X[i], X = [0.2,0.5,1,2,5,10,20,50,100,200]
       s = [−0.075,−0.066667,−0.048,−0.04,−0.020667,−0.0106,−0.0064,−0.003267,−0.00148,−0.00073][i]
       c = [1,0.998333,0.989,0.981,0.942333,0.892,0.85,0.787333,0.698,0.623][i]
       (beyond 200: s = −0.00073, c = 0.623)
q    = vis < 6 ? 0.585·vis^(1/3) : (vis > 80 ? 1.6 : 1.3)
eVis = exp(0.0569446^q · (−3.91/vis) · ad)
τ    = (c + s·exp(−0.19·alt)·cx) · eH2O · eVis ;  must be in [1.2e−7, 1]
if dd ≤ 1.2e−7 (closer than 0.6 m):  τ = (1 − τ)·1.5 + 1
```

The per-point distance is `rec[7]·0.001`: metres in, km internally (`MT_Process` @00104cb8).
MT key 7 takes millimetres (`×1e−6`).
With camera A's CO2 coefficient of 2200, τ is 1.00 at 0.6 m, 0.947 at 1 m and 0.835 at 3 m (RH 80 %).

**[A]** I have not checked which distance unit the app passes. If the readings look too hot for
distant targets, this is the first place to look.

## 6. Emissivity and reflected temperature (MT_BBtemp2Objtemp @00113100)

This is the Stefan–Boltzmann branch, used because λ1 and λ2 are 0. Temperatures are in K;
ε is emissivity, τ is atmospheric transmittance.

```
num  = 0.97·Tbb⁴ + 0.03·Tatm⁴ − (τ − ε·τ)·Trefl⁴ − (1 − τ)·Tatm⁴
Tobj = (num / (ε·τ))^¼ − 273.15
```

`MT_Process` checks the inputs:
- ε ∈ [0.005, 1]
- Trefl ≥ −273.15
- dist ≥ 0

There is an optional "sky reflection" floor (`h+0x4D2`), off by default.

## 7. Environment values in the live vendor pipeline

The values come from libMicroDM `doNucProcess` @0033ca90, "fillAdditionalThermometryParams":

1. It builds an MT instance with the calibration file (config 6) and the frame addlines (config 0xC).
2. It calls `MT_cal_predictEnv_interG` @00109cb0, which runs `MT_SetCoreParam_OnLine`:
   - ADDL1: addline row 0 sets FPA temperature, gear and sub.
   - `MT_SetADDL2Param_OnLine` @00121b0c: `MT_CalRiseTemp` @00110368 predicts rise, and
     ambient = Tf − rise.
   - `MT_SetBaseGray`.
3. It writes into addline row 1, as i32 slots:
   - slot 4: ambient × 1000
   - slot 14: baseGray (= `h44 − h3c + h34`)
   - slots 15–16: r1 and r2 × 1e7

`MT_CalRiseTemp` works in 3 s steps:
- FPA0 = mean of the first 10 samples.
- The warm-up slope selects a minimum rise: 2 (slope > 0.2), 3 (slope > 0.1), else 4.2.
- rise = min(max(Tf − FPA0, minimum rise), 5).

On a camera that has been running for a while, rise is about 4.2–5 °C. That puts the predicted
ambient at about FPA − 4.2 (about 35 °C here), which is used as Tatm.

User-set values:
- Emissivity, distance and reflected temperature are passed per measurement point.
- Humidity (MT key 6, ‰ → fraction) and the external-optics transmittance and temperature (keys
  0x14 and 0x15) are set through `MT_SetConfig(1, …)`. See `ReductionismCalculator` @0019283c.

MT key map (`MT_SetParam` @0010aadc):

| key | field | value unit |
|---|---|---|
| 5 | Tatm | m°C |
| 6 | RH | ‰ |
| 7 | distance | mm |
| 8 | altitude | — |
| 9 | visibility | — |
| 0x14 | optics transmittance | ×1000 |
| 0x15 | optics temperature | m°C |
| 0xF | calibration type | — |
| 0x1D | frame rate | — |

App-level defaults are set in the Flutter/Java layer, which I did not reverse **[A]**.
The script uses ε 0.95, Trefl 25 °C, distance 1 m and RH 50 %.

## 8. Gears (measurement ranges)

- The calibration file holds two gears.
  - Gear 0: clamp −40…180 °C, R/B/O/F 157861/1341.47/3668.17/3.678.
  - Gear 1: clamp −40…800 °C, R/B/O/F 41497.7/1615.09/2321.44/2.107.
- The marketed ranges are presumably −20…150 °C and 100…550 °C; those limits are not in this file.
- The background file has a matching NUC table per gear at `(gear)·0x800`: 20 bases for gear 0,
  10 bases for gear 1.
- MT selects the gear from addline word 13 (`h+0xF9`).

On the host, the vendor changes gear through `UVCDeviceControllor::cmdSetTempRange` @002a42e0 →
`AY1Version::setTempRange` → `NucProcessor::initWithGear`. That call selects the gear's background
table and smart data, and the MT gear.

**[A]** I could not confirm whether a USB command also changes the sensor gain mode:
- HCUSBSDK has no dedicated "temp range" command.
- The candidate thermometry basic param 2030/2031 (XU sub 3/0x01) returns status 9 on the P09.

Until this is known, treat gear 1 as unverified on real hot targets.

Test: running `--gear 1` (gear-1 bases and curve) on a gear-0 stream gives Y16 ≈ 4500 against a base
gray of 2464, which reads as about 290 °C. Gear 1 therefore needs the camera in its high-range mode,
and that mode is not yet known.

## 9. Swift implementation checklist

**Once per camera:**
- Download the TMMODULE file (§1) and cache it by serial.
- Parse C. Read gear 0 and gear 1 constants with sub = 1 and lens = 0.
- Compute `calibBase`, `Rc` and `Oc` per gear.

**Per frame:**
1. `Tf` from column 99. Smooth it (EMA) as the base selection already does.
2. `rise` = min(max(Tf − Tf_at_start, 4.2), 5); in practice use 4.2. `Tatm = Tf − rise`,
   unless the user sets the ambient temperature.
3. `r1`, `r2`, `base` (§3). These are about 20 flops; compute them once per frame.
4. `τ` from distance, RH and Tatm (§5). Recompute only when the inputs change.

**Per pixel or point:** Y16 (unsmoothed factory output) → `Tbb` (§4) → `Tobj` (§6).
- For a full frame, build a 16384-entry LUT from Y16 to °C once per frame.
  This is what the vendor's `GetGray2TempTableU16` does.

**Display:** min, max and spot values, using the same orientation as the image.

## 10. Sanity checks [M]

Settings: Python reference implementation, first frame, ε 0.95, distance 1 m, Trefl 25 °C, rise 4.2.

| capture | FPA | Y16 mean | T mean (min…max) |
|---|---|---|---|
| cov_idx1 (lens covered, camera A) | 40.4 | 4970 | 23.5 °C (22.2…25.0) |
| cov2_idx1 (covered, A) | 40.4 | 5005 | 24.9 °C (23.6…26.5) |
| scene_A (room) | 39.5 | 4942 | 21.5 °C (16.9…24.5) |
| s22_A (room with a person) | 39.6 | 4963 | 22.4 °C, max **35.0 °C** (head) |
| s21_A / cam1 | 39.4 / 34.5 | — | max 33.4 / 35.9 °C |

The `*_idx0` captures are the other camera (B). With A's tables they read −9…57 °C, which confirms
that the tables are per unit. Camera B needs its own TMMODULE file.

Sensitivity on s22, mean 22.4 °C baseline:

| change | mean / max |
|---|---|
| Tatm 22 °C | 22.8 / 35.3 |
| distance 0.5 m | 23.5 / 35.0 |
| ε 0.98 | 22.5 / 34.7 |
| rise 2 (hep −45) | 20.5 / 33.2 |

## Open points

- Whether NonStbComp (file 0a) shifts `nucOffset` on the P09. An error of 26 counts is 1 K.
- The exact FPA value the vendor writes into the MT addline, and the predicted ambient
  (MT_CalRiseTemp history).
- The distance unit that the app passes to MT.
- Gear switching on the device side.
- Compare against the original Android app pointed at the same target. The user offered a phone.

## 9. Ambient temperature and the "reads low" report (2026-12-14)

The iOS app was reported to read up to 5 °C lower than the Android vendor app.
Sensitivity tests on `s22_A.raw` (head and room), with the reference model:

| change | room | head |
|---|---|---|
| baseline (FPA from col 99, rise 4.2, ε 0.95, 1 m, refl 25) | 21.7 | 34.4 |
| FPA −3 °C / +3 °C | 18.6 / 24.7 | 31.5 / 37.3 |
| rise 2 | 19.7 | 32.7 |
| distance 3 m, air = FPA−4.2 (≈35 °C) | 19.7 | 34.2 |
| distance 3 m, air = 22 °C | 22.1 | 36.4 |

τ is 0.95 at 1 m and 0.84 at 3 m (and >1 at 0.3 m from the lens-offset term). Using the sensor's
ambient estimate (FPA−4.2 ≈ 35 °C) as the **air** temperature makes distant objects read low.
The vendor app has an "环境温度设置" (ambient temperature) setting, and its quick-start guide asks the
user to enter the room temperature. The apps now do the same:

- `MeasurementSettings.ambient` (default 23 °C) drives τ and the (1−τ)·Ta⁴ term.
  `ambientAuto` restores the old behaviour.
- The 0.03·Ta⁴ housing term still uses the sensor estimate.
- `MeasurementSettings.offset` is a user correction added to every reading.

Metadata row 120 word 1 × 0.02 gives about 30 °C, while column 99 gives about 40 °C. Using row 120
as the FPA makes everything about 11 °C too cold, so column 99 stays. Readings (max, min, spot,
rules) now use the frame before temporal smoothing; only the image is smoothed.

Still open: a side-by-side comparison with the vendor app on the same target, at a known distance
and ambient.
