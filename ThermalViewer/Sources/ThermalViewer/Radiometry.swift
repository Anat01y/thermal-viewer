import Foundation

/// Counts -> °C after the vendor's libMTlib (MT_CalcRealRespnsCoeff, MT_CalcBaseGray, MT_Gray2Temp,
/// MT_CalcAtmTrsmit, MT_BBtemp2Objtemp) using the camera's "TMMODULE" thermometry file
/// (command 2054 = class 3 / sub 0x0E). Port of re/temperature.py; see docs/TEMPERATURE.md.
final class RadiometricModel: RadiometricConverter, @unchecked Sendable {
    struct Gear {
        var tMin, tMax, calibFPA, calibOpt, kOff, kGain, R, B, O, F: Double
        var cavK0, hepT, hepC0, hepC1, cavK1: Double
        var rr: [Double]
        var atm: [Double]
    }
    struct State { var fpa: Float; var settings: MeasurementSettings; var r1, r2, R, B, O, F, base, tau, atmC: Double }

    let model: String
    let gears: [Gear]
    private var state: State?
    private let lock = NSLock()

    static let fileSize = 14404

    init?(data: Data) {
        guard data.count >= 0x44 + 0x3800, data.prefix(8) == Data("TMMODULE".utf8) else { return nil }
        let c = data.subdata(in: (data.startIndex + 0x44)..<(data.startIndex + 0x44 + 0x3800))
        func f(_ o: Int) -> Double { Double(c.withUnsafeBytes { Float(bitPattern: UInt32(littleEndian: $0.loadUnaligned(fromByteOffset: o, as: UInt32.self))) }) }
        model = String(decoding: c[(c.startIndex + 0x10)..<(c.startIndex + 0x30)].prefix { $0 != 0 }, as: UTF8.self)
        var gs: [Gear] = []
        for g in 0..<2 {
            let sub = 1, lens = 0
            let i5 = 4 * (0x19 * lens + 5 * g + sub), i9 = 4 * (0xe1 * lens + 0x2d * g + 9 * sub)
            let i17 = 4 * (0x55 * g + 0x11 * sub), i8 = 4 * (0x28 * g + 8 * sub)
            gs.append(Gear(tMin: f(0x50 + 4 * g), tMax: f(0x64 + 4 * g), calibFPA: f(0x26c + i5), calibOpt: f(0x460 + i5),
                           kOff: f(0xcf8 + i9), kGain: f(0xcfc + i9),
                           R: f(0x654 + i17), B: f(0x658 + i17), O: f(0x65c + i17), F: f(0x660 + i17),
                           cavK0: f(0x1e8c + i8), hepT: f(0x1e90 + i8), hepC0: f(0x1e94 + i8), hepC1: f(0x1e98 + i8),
                           cavK1: f(0x1e9c + i8),
                           rr: (0..<4).map { f(0x24cc + i8 + 4 * $0) },
                           atm: (0..<3).map { f(0x21ac + 0xa0 * lens + 0x20 * g + 4 * $0) }))
        }
        gears = gs
        guard gs[0].B > 0, gs[0].R > 0 else { return nil }
    }

    func celsius(counts: Float, fpaTemp: Float, settings: MeasurementSettings) -> Float? {
        guard counts.isFinite else { return nil }
        lock.lock()
        let st: State
        if let s = state, abs(s.fpa - fpaTemp) < 0.02, s.settings == settings { st = s }
        else { guard let s = makeState(fpa: fpaTemp, settings: settings) else { lock.unlock(); return nil }; state = s; st = s }
        lock.unlock()
        let p = gears[settings.highRange ? 1 : 0]
        // MT_Gray2Temp: gray -> blackbody temperature.
        let d = Double(counts) - st.base
        var g = st.r2 != 0 ? ((4 * st.r2 * d + st.r1 * st.r1).squareRoot() - st.r1) / (2 * st.r2) : d / st.r1
        g = g.rounded(.towardZero)
        guard g > st.O else { return Float(p.tMin + settings.offset) }   // same floor as the other clamps
        let tbb = min(max(st.B / log(st.F + st.R / (g - st.O)) - 273.15, p.tMin), p.tMax)
        // MT_BBtemp2Objtemp (Stefan-Boltzmann): emissivity, reflected and atmosphere.
        let e = settings.emissivity, tau = st.tau
        // Housing term from the sensor's own ambient estimate; atmosphere from the user's ambient
        // ("Ambient temperature" setting, like the vendor app) unless set to automatic.
        let air = settings.ambientAuto ? st.atmC : settings.ambient
        let tb4 = pow(tbb + 273.15, 4), th4 = pow(st.atmC + 273.15, 4), ta4 = pow(air + 273.15, 4)
        let tr4 = pow(settings.reflectedTemp + 273.15, 4)
        let num = 0.97 * tb4 + 0.03 * th4 - (tau - e * tau) * tr4 - (1 - tau) * ta4
        // Colder than the model can represent with this emissivity: clamp to the range floor so the
        // curve stays monotonic (falling back to tbb here jumped back up by ~130 °C).
        guard num > 0, e > 0, tau > 0 else { return Float(p.tMin + settings.offset) }
        return Float(max(pow(num / (e * tau), 0.25) - 273.15, p.tMin) + settings.offset)
    }

    private func makeState(fpa fpaF: Float, settings: MeasurementSettings) -> State? {
        let p = gears[settings.highRange ? 1 : 0]
        let fpa = Double(fpaF)
        let rise = 4.2                         // FPA - ambient (vendor MT_CalRiseTemp estimate, 2...5)
        let atmC = fpa - rise
        let x = (fpa - p.calibFPA) / 1e4
        let r1 = 1 + p.rr[0] * x + p.rr[1] * x * x
        var r2 = p.rr[2] * x + p.rr[3] * x * x
        if abs(r2) < 1.1920929e-07 { r2 = 0 }
        guard (0.01...5).contains(r1) else { return nil }
        let R = p.R * p.kGain
        let oAbs = p.kGain * p.O + p.kOff
        let B = p.B, F = p.F
        let calibBase = Double(Int(oAbs + R / (exp(B / (p.calibFPA + 273.15)) - F)))
        let O = oAbs - calibBase
        let gCav = Double(Int(R / (exp(B / (fpa + 273.15)) - F) + O))
        let dCav = Double(Int(r1 * gCav + r2 * gCav * gCav))
        let dT = fpa - p.calibFPA
        var base = Double(Int(calibBase - (p.cavK0 + dT * p.cavK1) * dCav))
        // Housing ("rise") term.
        let calibRise = p.calibFPA - p.calibOpt, t = p.hepT, c0 = p.hepC0, c1 = p.hepC1
        var hep: Double
        if calibRise <= t { hep = rise <= t ? c0 * (rise - calibRise) : (t - calibRise) * c0 + (rise - t) * c1 }
        else { hep = rise <= t ? (rise - t) * c0 + (t - calibRise) * c1 : c1 * (rise - calibRise) }
        base -= Double(Int(min(max(hep, -1000), 1000)))
        let tau = Self.atmTransmittance(p.atm, distance: settings.distance,
                                        atmC: settings.ambientAuto ? atmC : settings.ambient, rh: settings.humidity / 100)
        return State(fpa: fpaF, settings: settings, r1: r1, r2: r2, R: R, B: B, O: O, F: F, base: base, tau: tau, atmC: atmC)
    }

    /// MT_CalcAtmTrsmit.
    static func atmTransmittance(_ a: [Double], distance: Double, atmC T: Double, rh: Double,
                                 altKm: Double = 0.03, visKm: Double = 10000) -> Double {
        let d = distance / 1000 + a[2] * -0.001
        let dd = d * a[0]
        var co2 = abs(d * a[1])
        let ad = abs(dd)
        let wv = 4.7773213 + 0.34115455 * T + 0.009551351 * T * T + 0.00016431521 * pow(T, 3) + 2.4755598e-06 * pow(T, 4)
        let eH2O = exp(wv * rh * (exp(altKm * -0.0654) * ad) * -0.015912805)
        co2 = min(co2, 200)
        let xs: [Double] = [0.2, 0.5, 1, 2, 5, 10, 20, 50, 100, 200]
        let sl: [Double] = [-0.075, -0.066667, -0.048, -0.04, -0.020667, -0.0106, -0.0064, -0.003267, -0.00148, -0.00073]
        let ic: [Double] = [1, 0.998333, 0.989, 0.981, 0.942333, 0.892, 0.85, 0.787333, 0.698, 0.623]
        var s = -0.00073, c = 0.623
        for (i, xv) in xs.enumerated() where co2 <= xv { s = sl[i]; c = ic[i]; break }
        let q = visKm < 6 ? 0.585 * pow(visKm, 1.0 / 3) : (visKm > 80 ? 1.6 : 1.3)
        let eVis = exp(pow(0.0569446, q) * (-3.91 / visKm) * ad)
        var tau = (c + s * exp(altKm * -0.19) * co2) * eH2O * eVis
        if dd <= 1.1920929e-07 { tau = (1 - tau) * 1.5 + 1 }
        return min(max(tau, 0.05), 1)
    }
}

extension FactoryTables {
    static let thermometryCommand: (UInt8, UInt8) = (0x03, 0x0E)

    /// Radiometric model from the cache, or from `download` (then cached).
    static func radiometry(serial: String, download: () -> Data?) -> RadiometricModel? {
        let file = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("ThermalViewer/Factory/\(serial.replacingOccurrences(of: "/", with: "_"))_thermometry.bin")
        if let d = try? Data(contentsOf: file), let m = RadiometricModel(data: d) { return m }
        guard let d = download(), let m = RadiometricModel(data: d) else { return nil }
        try? FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? d.write(to: file, options: .atomic)
        return m
    }
}
