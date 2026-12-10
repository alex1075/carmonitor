import Foundation

/// User-chosen poll tiers by command key ("7E0:22DA9F"), one file per VIN. Mirrors PollPlan.kt, same JSON format,
/// so a plan exported from the Android app (or written by hand) imports unchanged. Commands it doesn't list keep
/// the logger's own tiers.
public struct PollPlan: Sendable, Equatable {
    public static let format = "carmonitor-pollplan-1"
    /// Logger tier numbers.
    public static let names: [Int: String] = [2: "fast", 1: "medium", 0: "slow"]

    public let vin: String
    public let tiers: [String: Int]
    public init(vin: String, tiers: [String: Int]) { self.vin = vin; self.tiers = tiers }

    public struct Invalid: Error, LocalizedError, Equatable {
        public let message: String
        public var errorDescription: String? { message }
    }

    /// Throws Invalid with a message the user can act on.
    public static func fromJson(_ data: Data) throws -> PollPlan {
        guard let m = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { throw Invalid(message: "not a JSON object") }
        guard m["format"] as? String == format else { throw Invalid(message: "not a poll plan (format must be \(format))") }
        guard let vin = (m["vin"] as? String)?.trimmingCharacters(in: .whitespaces), !vin.isEmpty else {
            throw Invalid(message: "poll plan has no VIN")
        }
        guard let raw = m["tiers"] as? [String: Any] else { throw Invalid(message: "poll plan has no \"tiers\" object") }
        var tiers: [String: Int] = [:]
        for (k, v) in raw {
            let key = k.trimmingCharacters(in: .whitespaces).uppercased()
            guard key.range(of: "^[0-9A-F]{3}:[0-9A-F]{2,}$", options: .regularExpression) != nil else {
                throw Invalid(message: "bad command key \"\(k)\" (expected header:request, e.g. 7E0:22DA9F)")
            }
            guard let name = v as? String, let t = names.first(where: { $0.value == name })?.key else {
                throw Invalid(message: "bad tier \"\(v)\" for \(key) (fast, medium or slow)")
            }
            tiers[key] = t
        }
        return PollPlan(vin: vin, tiers: tiers)
    }

    public func toJson() -> Data {
        let body: [String: Any] = ["format": PollPlan.format, "vin": vin, "tiers": tiers.mapValues { PollPlan.names[$0]! }]
        return (try? JSONSerialization.data(withJSONObject: body, options: [.prettyPrinted, .sortedKeys])) ?? Data()
    }

    public static func fileName(vin: String) -> String {
        vin.replacingOccurrences(of: "[^A-Za-z0-9]", with: "_", options: .regularExpression) + ".json"
    }
    public static func load(dir: URL, vin: String) -> PollPlan? {
        (try? Data(contentsOf: dir.appendingPathComponent(fileName(vin: vin)))).flatMap { try? fromJson($0) }
    }
    public func save(dir: URL) throws {
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try toJson().write(to: dir.appendingPathComponent(PollPlan.fileName(vin: vin)))
    }
}

public enum Vin {
    /// VIN from a Mode 09 PID 02 reply (after the 49 02 echo): an optional item count, then 17 ASCII characters.
    public static func parse(_ data: Data) -> String? {
        var bytes = [UInt8](data)
        if bytes.count == 18 { bytes.removeFirst() }
        let s = String(decoding: bytes, as: UTF8.self).filter { $0.isASCII && ($0.isLetter || $0.isNumber) }
        return s.count == 17 ? s.uppercased() : nil
    }
}
