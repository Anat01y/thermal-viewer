import Foundation

/// Object parameters for temperature measurement, as in the original app.
struct MeasurementSettings: Codable, Equatable {
    var emissivity: Double = 0.95
    var reflectedTemp: Double = 20      // °C
    var distance: Double = 1.0          // m
    var humidity: Double = 50           // %
    /// Air temperature between camera and object. Automatic = sensor estimate (FPA − 4.2 °C, often too warm).
    var ambientAuto = false
    var ambient: Double = 23            // °C
    /// User correction added to every reading (°C), e.g. to match a reference thermometer.
    var offset: Double = 0
    var fahrenheit = false
    /// High-temperature range ("gear 2") instead of the normal range.
    var highRange = false
    // Alarms (°C).
    var alarmHighOn = false
    var alarmHigh: Double = 60
    var alarmLowOn = false
    var alarmLow: Double = 0
    // Display of readings.
    var showMax = true
    var showMin = true
    var showCenter = true
    /// Rule readings next to each rule (true) or listed in the top-left corner (false).
    var labelsAtRules = true

    init() {}
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let d = MeasurementSettings()
        emissivity = (try? c.decode(Double.self, forKey: .emissivity)) ?? d.emissivity
        reflectedTemp = (try? c.decode(Double.self, forKey: .reflectedTemp)) ?? d.reflectedTemp
        distance = (try? c.decode(Double.self, forKey: .distance)) ?? d.distance
        humidity = (try? c.decode(Double.self, forKey: .humidity)) ?? d.humidity
        ambientAuto = (try? c.decode(Bool.self, forKey: .ambientAuto)) ?? d.ambientAuto
        ambient = (try? c.decode(Double.self, forKey: .ambient)) ?? d.ambient
        offset = (try? c.decode(Double.self, forKey: .offset)) ?? d.offset
        fahrenheit = (try? c.decode(Bool.self, forKey: .fahrenheit)) ?? d.fahrenheit
        highRange = (try? c.decode(Bool.self, forKey: .highRange)) ?? d.highRange
        alarmHighOn = (try? c.decode(Bool.self, forKey: .alarmHighOn)) ?? d.alarmHighOn
        alarmHigh = (try? c.decode(Double.self, forKey: .alarmHigh)) ?? d.alarmHigh
        alarmLowOn = (try? c.decode(Bool.self, forKey: .alarmLowOn)) ?? d.alarmLowOn
        alarmLow = (try? c.decode(Double.self, forKey: .alarmLow)) ?? d.alarmLow
        showMax = (try? c.decode(Bool.self, forKey: .showMax)) ?? d.showMax
        showMin = (try? c.decode(Bool.self, forKey: .showMin)) ?? d.showMin
        showCenter = (try? c.decode(Bool.self, forKey: .showCenter)) ?? d.showCenter
        labelsAtRules = (try? c.decode(Bool.self, forKey: .labelsAtRules)) ?? d.labelsAtRules
    }

    /// Alarm state for a frame: "high", "low" or nil.
    func alarm(_ f: ProcessedFrame) -> String? {
        guard let c = f.celsius else { return nil }
        if alarmHighOn, Double(c(f.maxValue)) >= alarmHigh { return "high" }
        if alarmLowOn, Double(c(f.minValue)) <= alarmLow { return "low" }
        return nil
    }

    /// Presets for common materials (emissivity).
    static let materials: [(String, Double)] = [
        ("Human skin", 0.98), ("Water", 0.96), ("Matte paint", 0.95), ("Wood", 0.90), ("Concrete", 0.92),
        ("Brick", 0.93), ("Plastic", 0.92), ("Rubber", 0.93), ("Paper", 0.93), ("Glass", 0.92),
        ("Oxidised steel", 0.80), ("Anodised aluminium", 0.77), ("Polished metal", 0.10),
    ]

    /// A display value: temperature when the frame carries a radiometric conversion, otherwise counts.
    func value(_ counts: Float, _ f: ProcessedFrame) -> Double {
        guard let c = f.celsius?(counts) else { return Double(counts) }
        return fahrenheit ? Double(c) * 9 / 5 + 32 : Double(c)
    }

    /// °C to the display unit and back, for settings entered in the user's unit.
    func toUnit(_ c: Double) -> Double { fahrenheit ? c * 9 / 5 + 32 : c }
    func fromUnit(_ v: Double) -> Double { fahrenheit ? (v - 32) * 5 / 9 : v }
    var unit: String { fahrenheit ? "°F" : "°C" }

    func unitLabel(_ f: ProcessedFrame) -> String {
        f.celsius == nil ? "counts" : (fahrenheit ? "°F" : "°C")
    }

    func format(_ counts: Float, _ f: ProcessedFrame) -> String {
        let v = value(counts, f)
        return f.celsius == nil ? "\(Int(v.rounded()))" : String(format: "%.1f%@", v, fahrenheit ? "°F" : "°C")
    }
}

/// Converts corrected image counts to object temperature in °C. Filled in by the radiometric model
/// (see docs/TEMPERATURE.md); nil means only relative counts are available.
protocol RadiometricConverter: AnyObject {
    func celsius(counts: Float, fpaTemp: Float, settings: MeasurementSettings) -> Float?
}
