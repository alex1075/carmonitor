import Foundation
import CarMonitorKit

/// The same cases as the Android core's fuel and units tests, so the two ports agree.
func fuelTests() async throws {
    func near(_ a: Double?, _ b: Double, _ what: String) { check(a != nil && abs(a! - b) < 0.01, "\(what): \(String(describing: a)) vs \(b)") }

    // Diesel with airflow but no lambda / O2: assumed lambda 1.8. 10 g/s -> 10 / (14.5 * 1.8) * 3600 / 832 L/h.
    let f = FuelTracker(fuel: .diesel, tankLitres: 58)
    var vals: [String: Double] = ["MAF": 10, "VSS": 60]
    f.startTrip()
    f.update(0, { vals[$0] }, speedKmh: 60)
    near(f.rateLh, 10 / (14.5 * 1.8) * 3600 / 832, "assumed-lambda rate")
    eq(f.source, .estimatedMafAssumed, "source: assumed lambda")
    near(f.instantLPer100, f.rateLh! / 60 * 100, "instant economy")
    // An hour of 30 s steps at 60 km/h: 60 km and rate x 1 h of fuel.
    for i in 1...120 { f.update(Int64(i) * 30_000, { vals[$0] }, speedKmh: 60) }
    near(f.tripLPer100, f.rateLh! / 60 * 100, "trip economy")
    f.endTrip()
    check(f.longRunLPer100 == nil, "an assumed lambda never seeds the long-run average")

    // A measured rate wins and does feed the average.
    let m = FuelTracker(fuel: .diesel, tankLitres: 58)
    vals = ["FUEL_RATE": 3, "MAF": 10]
    m.startTrip()
    for i in 0...120 { m.update(Int64(i) * 30_000, { vals[$0] }, speedKmh: 60) }
    eq(m.source, .measured, "source: measured")
    near(m.tripLPer100, 5, "3 L/h at 60 km/h = 5 L/100 km")
    m.endTrip()
    near(m.longRunLPer100, 5, "long-run average seeded")

    // Petrol never uses the assumed lambda.
    let p = FuelTracker(fuel: .petrol, tankLitres: 50)
    p.update(0, { ["MAF": 10][$0] }, speedKmh: 30)
    check(p.rateLh == nil && p.source == .none, "petrol without lambda: no estimate")

    // Remaining fuel and range from the level, smoothed.
    let r = FuelTracker(fuel: .diesel, tankLitres: 60, longRunLPer100: 6)
    for _ in 0..<12 { r.observeLevel { ["FLI": 50][$0] } }
    near(r.remainingLitres { _ in nil }, 30, "half of a 60 L tank")
    near(r.rangeKm { _ in nil }, 500, "30 L at 6 L/100 km")

    // State survives a restart.
    let s = FuelTracker(fuel: .diesel, tankLitres: 60)
    s.restore(r.state())
    near(s.longRunLPer100, 6, "restored long-run average")

    eq(FuelType.fromJ1979("DSL"), .diesel, "0151 DSL"); eq(FuelType.fromJ1979("GAS"), .petrol, "0151 GAS")

    let uk = Units(imperialSpeed: true, gallons: true, fahrenheit: true)
    near(uk.speed(100), 62.1371, "km/h to mph"); near(uk.temp(100), 212, "C to F")
    near(uk.economy(5), 56.4962, "5 L/100 km in UK mpg"); eq(uk.economyUnit, "mpg", "mpg unit")
    eq(Units().economyUnit, "L/100 km", "metric economy unit")
}
