import Foundation

/// Swift port of the Android core's Fuel.kt and Units.kt: fuel rate, economy, remaining fuel and range, and
/// display units. Keep the two in step; the self-tests pin the same numbers.

public enum FuelType: String, Sendable {
    case diesel, petrol
    public var stoichAfr: Double { self == .diesel ? 14.5 : 14.7 }
    public var densityGPerL: Double { self == .diesel ? 832.0 : 745.0 }

    /// J1979 PID 0151 as OBDb decodes it ("DSL", "GAS", "Diesel"); nil if unknown or other.
    public static func fromJ1979(_ v: String) -> FuelType? {
        let u = v.uppercased()
        if u.contains("DSL") || u.contains("DIESEL") { return .diesel }
        if u == "GAS" || u.contains("GASOLINE") || u.contains("PETROL") || u.hasPrefix("BI_GAS") { return .petrol }
        return nil
    }
}

/// How fuel use is being measured.
public enum FuelSource: String, Sendable {
    case measured, injectionQuantity, estimatedMafLambda, estimatedMafO2, estimatedMafAssumed, fuelLevel, none
}

/// Best source first: measured rate, injection quantity, MAF with lambda / O2 %, MAF with an assumed lambda
/// (diesel), then fuel level. See Fuel.kt for the reasoning behind each step.
public final class FuelTracker {
    public var fuel: FuelType
    private let tankLitres: Double?
    public private(set) var longRunLPer100: Double?
    private let cylinders: Int
    private let assumedLambda: Double?

    public private(set) var source = FuelSource.none
    public private(set) var rateLh: Double?
    public private(set) var instantLPer100: Double?
    private var rateLitres = 0.0
    private var tripKm = 0.0
    private var lastTs: Int64?

    private var levelWin: [Double] = []
    private var tripStartL: Double?
    public private(set) var baselineL: Double?
    public private(set) var kmSinceBaseline = 0.0
    private var lastSmoothedL: Double?
    public private(set) var smoothedLitres: Double?

    public init(fuel: FuelType, tankLitres: Double?, longRunLPer100: Double? = nil, cylinders: Int = 4, assumedLambda: Double? = 1.8) {
        self.fuel = fuel; self.tankLitres = tankLitres; self.longRunLPer100 = longRunLPer100
        self.cylinders = cylinders; self.assumedLambda = assumedLambda
    }

    private var levelMode: Bool { source == .fuelLevel || source == .none }

    public var tripLitres: Double {
        levelMode ? max(0, (tripStartL ?? 0) - (smoothedLitres ?? tripStartL ?? 0)) : rateLitres
    }

    public var tripLPer100: Double? {
        let minKm = levelMode ? 15.0 : 0.5
        return tripKm >= minKm && tripLitres > 0 ? tripLitres / tripKm * 100 : nil
    }

    public var fillToFillLPer100: Double? {
        guard let b = baselineL, let now = smoothedLitres else { return nil }
        let used = b - now
        return kmSinceBaseline >= 30 && used >= 2 ? used / kmSinceBaseline * 100 : nil
    }

    public func startTrip() { rateLitres = 0; tripKm = 0; lastTs = nil; tripStartL = smoothedLitres }

    public func endTrip() {
        if let f = fillToFillLPer100, (1.0...40.0).contains(f) { longRunLPer100 = f; return }
        if levelMode || source == .estimatedMafAssumed { return }
        guard let t = tripLPer100, tripKm >= 2, (1.0...40.0).contains(t) else { return }
        if let prev = longRunLPer100 {
            let w = min(max(tripKm / 1000, 0.01), 0.5)
            longRunLPer100 = prev * (1 - w) + t * w
        } else { longRunLPer100 = t }
    }

    public func observeLevel(_ v: (String) -> Double?) {
        guard let l = rawLitres(v) else { return }
        levelWin.append(l)
        if levelWin.count > 60 { levelWin.removeFirst() }
        if levelWin.count < 5 { return }
        let sm = levelWin.sorted()[levelWin.count / 2]
        smoothedLitres = sm
        if tripStartL == nil && levelWin.count >= 10 { tripStartL = sm }
        let prev = lastSmoothedL
        let jump = max(4.0, (tankLitres ?? 50) * 0.08)
        if baselineL == nil || (prev != nil && sm - prev! > jump) {
            baselineL = sm; kmSinceBaseline = 0
            if prev != nil { tripStartL = sm }
        }
        if levelWin.count >= 10 { lastSmoothedL = sm }
    }

    /// Once per step while a trip is active; t in ms.
    public func update(_ t: Int64, _ v: (String) -> Double?, speedKmh: Double?) {
        rateLh = computeRate(v)
        if rateLh == nil && smoothedLitres != nil { source = .fuelLevel }
        let dt = lastTs.map { Double(t - $0) / 3_600_000 }
        lastTs = t
        if let dt, dt > 0, dt < 0.01 {
            if let r = rateLh { rateLitres += r * dt }
            if let s = speedKmh { let km = s * dt; tripKm += km; kmSinceBaseline += km }
        }
        if let s = speedKmh, s > 5, let r = rateLh { instantLPer100 = r / s * 100 } else { instantLPer100 = nil }
    }

    private func computeRate(_ v: (String) -> Double?) -> Double? {
        if let r = v("FUEL_RATE"), (0...200).contains(r) { source = .measured; return r }
        if let r = v("FUEL_RATE_ALT") ?? v("VFUEL_RATE"), (0...50).contains(r) { source = .measured; return r * 3600 / fuel.densityGPerL }
        if let r = v("CX5_ENG_FUEL_RATE"), (0...200).contains(r) { source = .measured; return r }
        if let q = v("MZD_INJ_QTY") ?? v("INJ_QTY"), (0...150).contains(q), let rpm = v("RPM") {
            source = .injectionQuantity
            return q * Double(cylinders) * rpm / 2 * 60 / 1e6
        }
        if let maf = v("MAFA") ?? v("MAF"), (0...700).contains(maf) {
            if let l = v("LAMBDA11"), (0.6...20).contains(l) { source = .estimatedMafLambda; return gps(maf, l) }
            if let o2 = v("O2S11_PCT"), (0...20.95).contains(o2) {
                source = .estimatedMafO2
                return o2 > 20.3 ? 0 : gps(maf, min(20.9 / (20.9 - o2), 20))
            }
            if fuel == .diesel, let l = assumedLambda { source = .estimatedMafAssumed; return gps(maf, l) }
        }
        source = .none
        return nil
    }

    private func gps(_ maf: Double, _ lambda: Double) -> Double { maf / (fuel.stoichAfr * lambda) * 3600 / fuel.densityGPerL }

    private func rawLitres(_ v: (String) -> Double?) -> Double? {
        if let l = v("CX5_FLV"), (0...200).contains(l) { return l }
        if let pct = v("FLI") ?? v("CX5_FLI"), (0...100).contains(pct), let tank = tankLitres { return tank * pct / 100 }
        return nil
    }

    public func remainingLitres(_ v: (String) -> Double?) -> Double? { smoothedLitres ?? rawLitres(v) }

    public func rangeKm(_ v: (String) -> Double?) -> Double? {
        guard let rem = remainingLitres(v), let avg = fillToFillLPer100 ?? longRunLPer100 ?? tripLPer100, avg > 0 else { return nil }
        return rem / avg * 100
    }

    /// Persisted between drives.
    public func state() -> [String: Double] {
        var m: [String: Double] = ["kmSinceBaseline": kmSinceBaseline]
        if let v = longRunLPer100 { m["longRunLPer100"] = v }
        if let v = baselineL { m["baselineL"] = v }
        if let v = lastSmoothedL { m["lastL"] = v }
        return m
    }

    public func restore(_ m: [String: Double]) {
        if let v = m["longRunLPer100"] { longRunLPer100 = v }
        if let v = m["baselineL"] { baselineL = v }
        if let v = m["kmSinceBaseline"] { kmSinceBaseline = v }
        if let v = m["lastL"] { lastSmoothedL = v }
    }
}

/// Display-only units: everything is logged and sent to Home Assistant in metric (Units.kt).
public struct Units: Sendable, Equatable {
    public var imperialSpeed = false, gallons = false, fahrenheit = false
    public init(imperialSpeed: Bool = false, gallons: Bool = false, fahrenheit: Bool = false) {
        self.imperialSpeed = imperialSpeed; self.gallons = gallons; self.fahrenheit = fahrenheit
    }
    public static let kmToMi = 0.621371, lPerUkGal = 4.54609, mpgUkFactor = 282.481
    public func speed(_ kmh: Double) -> Double { imperialSpeed ? kmh * Units.kmToMi : kmh }
    public var speedUnit: String { imperialSpeed ? "mph" : "km/h" }
    public func distance(_ km: Double) -> Double { imperialSpeed ? km * Units.kmToMi : km }
    public var distanceUnit: String { imperialSpeed ? "mi" : "km" }
    public func temp(_ c: Double) -> Double { fahrenheit ? c * 9 / 5 + 32 : c }
    public var tempUnit: String { fahrenheit ? "°F" : "°C" }
    public func volume(_ l: Double) -> Double { gallons ? l / Units.lPerUkGal : l }
    public var volumeUnit: String { gallons ? "gal" : "L" }
    /// UK mpg with gallons, L/100 km with litres.
    public func economy(_ lPer100: Double) -> Double { gallons ? Units.mpgUkFactor / lPer100 : lPer100 }
    public var economyUnit: String { gallons ? "mpg" : "L/100 km" }
}
