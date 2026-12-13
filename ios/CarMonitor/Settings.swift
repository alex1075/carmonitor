import Foundation
import Security
import CarMonitorKit

/// Choices kept on the phone. The webhook URL is the only credential, so it lives in the Keychain.
final class Settings {
    private let d = UserDefaults.standard

    var adapterId: UUID? {
        get { d.string(forKey: "adapterId").flatMap(UUID.init) }
        set { d.set(newValue?.uuidString, forKey: "adapterId") }
    }
    var adapterName: String { get { d.string(forKey: "adapterName") ?? "" } set { d.set(newValue, forKey: "adapterName") } }
    var vehicleRepo: String { get { d.string(forKey: "vehicleRepo") ?? "" } set { d.set(newValue, forKey: "vehicleRepo") } }
    var vehicleLabel: String { get { d.string(forKey: "vehicleLabel") ?? "" } set { d.set(newValue, forKey: "vehicleLabel") } }
    var vehicleFile: String { get { d.string(forKey: "vehicleFile") ?? "" } set { d.set(newValue, forKey: "vehicleFile") } }
    /// 0 = not set.
    var year: Int { get { d.integer(forKey: "year") } set { d.set(newValue, forKey: "year") } }
    var gps: Bool { get { d.object(forKey: "gps") as? Bool ?? true } set { d.set(newValue, forKey: "gps") } }
    var uploadPast: Bool { get { d.bool(forKey: "uploadPast") } set { d.set(newValue, forKey: "uploadPast") } }
    var autoStart: Bool { get { d.bool(forKey: "autoStart") } set { d.set(newValue, forKey: "autoStart") } }
    /// Read from the car (09 02) on connect; keys the poll plan.
    var vin: String { get { d.string(forKey: "vin") ?? "" } set { d.set(newValue, forKey: "vin") } }
    var tankLitres: Double { get { d.double(forKey: "tankLitres") } set { d.set(newValue, forKey: "tankLitres") } }
    /// Poll mode: "auto" (by due time) or "slots" (fixed share per round), as on Android.
    var pollMode: String { get { d.string(forKey: "pollMode") ?? "auto" } set { d.set(newValue, forKey: "pollMode") } }
    var fastSlots: Int { get { d.object(forKey: "fastSlots") as? Int ?? 3 } set { d.set(newValue, forKey: "fastSlots") } }
    var mediumSlots: Int { get { d.object(forKey: "mediumSlots") as? Int ?? 2 } set { d.set(newValue, forKey: "mediumSlots") } }
    var mph: Bool { get { d.bool(forKey: "mph") } set { d.set(newValue, forKey: "mph") } }
    var gallons: Bool { get { d.bool(forKey: "gallons") } set { d.set(newValue, forKey: "gallons") } }
    var fahrenheit: Bool { get { d.bool(forKey: "fahrenheit") } set { d.set(newValue, forKey: "fahrenheit") } }
    var units: Units { Units(imperialSpeed: mph, gallons: gallons, fahrenheit: fahrenheit) }
    /// "system", "light" or "dark", as on Android.
    var theme: String { get { d.string(forKey: "theme") ?? "system" } set { d.set(newValue, forKey: "theme") } }
    /// "extended" (cards) or "compact" (one list), as on Android.
    var layout: String { get { d.string(forKey: "layout") ?? "extended" } set { d.set(newValue, forKey: "layout") } }
    /// Diesel fuel estimate from airflow when the car reports no lambda / O2 %; 0 turns it off.
    var assumedLambda: Double { get { d.object(forKey: "assumedLambda") as? Double ?? 1.8 } set { d.set(newValue, forKey: "assumedLambda") } }
    /// Poll the sweep's unidentified DIDs as raw candidates (PID hunting).
    var logSweepHits: Bool { get { d.object(forKey: "logSweepHits") as? Bool ?? true } set { d.set(newValue, forKey: "logSweepHits") } }
    /// Unvalidated overlay DIDs as Home Assistant sensors.
    var candidates: Bool { get { d.object(forKey: "candidates") as? Bool ?? true } set { d.set(newValue, forKey: "candidates") } }
    /// Fuel tracker state between drives (long-run economy, fill-to-fill baseline).
    var fuelState: [String: Double] {
        get { d.dictionary(forKey: "fuelState") as? [String: Double] ?? [:] }
        set { d.set(newValue, forKey: "fuelState") }
    }

    /// Command keys that answered, per vehicle and year, so discovery runs once.
    func supported(for key: String) -> [String]? { d.stringArray(forKey: "supported." + key) }
    func setSupported(_ keys: [String]?, for key: String) { d.set(keys, forKey: "supported." + key) }
    var vehicleKey: String { (vehicleRepo.isEmpty ? "generic" : vehicleRepo) + "." + String(year) }

    var webhookUrl: String {
        get { Keychain.get("webhookUrl") ?? "" }
        set { Keychain.set("webhookUrl", newValue) }
    }
}

enum Keychain {
    private static func query(_ key: String) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: "carmonitor", kSecAttrAccount as String: key]
    }

    static func get(_ key: String) -> String? {
        var q = query(key)
        q[kSecReturnData as String] = true
        q[kSecMatchLimit as String] = kSecMatchLimitOne
        var out: AnyObject?
        guard SecItemCopyMatching(q as CFDictionary, &out) == errSecSuccess, let data = out as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }

    static func set(_ key: String, _ value: String) {
        SecItemDelete(query(key) as CFDictionary)
        if value.isEmpty { return }
        var q = query(key)
        q[kSecValueData as String] = Data(value.utf8)
        q[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        SecItemAdd(q as CFDictionary, nil)
    }
}
