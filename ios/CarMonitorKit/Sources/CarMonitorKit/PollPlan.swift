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

/// Discovery-sweep hits (DIDs no signalset describes) for one car, as the Android app stores them: from an exported
/// profile ("carmonitor-profile-…", its "sweepHits") or a per-VIN sweep file ({"vin", "sweepHits"}). The iPhone
/// app has no sweep of its own, so importing these is how it learns which extra DIDs answer.
public struct SweepHits: Sendable, Equatable {
    public let vin: String
    public let keys: [String]
    /// Mode 01 / signalset commands the profile found supported (lets the phone skip discovery).
    public let supported: [String]
    public let modelYear: Int?

    public init(vin: String, keys: [String], supported: [String] = [], modelYear: Int? = nil) {
        self.vin = vin; self.keys = keys; self.supported = supported; self.modelYear = modelYear
    }

    public static func fromJson(_ data: Data) throws -> SweepHits {
        guard let m = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { throw PollPlan.Invalid(message: "not a JSON object") }
        if let f = m["format"] as? String, f.hasPrefix("carmonitor-pollplan") {
            throw PollPlan.Invalid(message: "that's a poll plan: use Import poll plan")
        }
        guard let vin = (m["vin"] as? String)?.trimmingCharacters(in: .whitespaces), !vin.isEmpty else {
            throw PollPlan.Invalid(message: "no VIN in the file (discover on the Android app first)")
        }
        let hits = (m["sweepHits"] as? [[String: Any]] ?? []).compactMap { $0["key"] as? String }.map { $0.uppercased() }
            .filter { $0.range(of: "^[0-9A-F]{3}:22[0-9A-F]{4}$", options: .regularExpression) != nil }
        let supported = (m["results"] as? [[String: Any]] ?? []).filter { $0["support"] as? String == "SUPPORTED" }
            .compactMap { $0["key"] as? String }
        if hits.isEmpty && supported.isEmpty { throw PollPlan.Invalid(message: "no sweep hits or discovery results in the file") }
        return SweepHits(vin: vin, keys: Array(Set(hits)).sorted(), supported: supported, modelYear: (m["modelYear"] as? NSNumber)?.intValue)
    }

    public func toJson() -> Data {
        let body: [String: Any] = ["vin": vin, "sweepHits": keys.map { ["key": $0] }]
        return (try? JSONSerialization.data(withJSONObject: body, options: [.prettyPrinted, .sortedKeys])) ?? Data()
    }

    public static func load(dir: URL, vin: String) -> SweepHits? {
        (try? Data(contentsOf: dir.appendingPathComponent(PollPlan.fileName(vin: vin)))).flatMap { try? fromJson($0) }
    }
    /// Only ever added to, like Android's per-VIN sweep file.
    public func merged(into dir: URL) throws -> SweepHits {
        let old = SweepHits.load(dir: dir, vin: vin)?.keys ?? []
        let all = SweepHits(vin: vin, keys: Array(Set(old + keys)).sorted())
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try all.toJson().write(to: dir.appendingPathComponent(PollPlan.fileName(vin: vin)))
        return all
    }

    /// Sweep hits that no signalset describes, as raw 16-bit candidates (Android LoggerEngine.buildPolled):
    /// unvalidated, so every reading goes to the CSV with its raw hex, slow tier unless a poll plan says otherwise.
    public static func commands(_ keys: [String], except known: Set<String>) -> [Command] {
        keys.filter { !known.contains($0) }.compactMap { key in
            let p = key.split(separator: ":").map(String.init)
            guard p.count == 2, p[1].hasPrefix("22"), p[1].count == 6 else { return nil }
            let hdr = p[0], did = String(p[1].dropFirst(2))
            var fmt = Fmt(); fmt.len = 16
            return Command(hdr: hdr, rax: SignalSet.defaultRx(hdr), service: "22", pid: did, freq: 10, filter: nil,
                           debug: true, validated: false, source: "sweep",
                           signals: [Signal(id: "SWEEP_\(hdr)_\(did)", name: "Sweep \(key)", path: "Sweep", fmt: fmt, hidden: false, suggestedMetric: nil)])
        }
    }
}

/// Car sync with the Home Assistant integration (same webhook as the drives): send what this phone knows about the
/// car, get back HA's merge. Sweep hits are a union (including SWEEP_* signals HA already has from the Android
/// app); a poll plan sent replaces HA's, and a phone without one receives HA's.
public enum CarSync {
    public static func request(vin: String, sweep: [String], plan: PollPlan?) -> Data {
        var car: [String: Any] = ["vin": vin, "sweepHits": sweep]
        if let p = plan { car["pollPlan"] = p.tiers.mapValues { PollPlan.names[$0]! } }
        return (try? JSONSerialization.data(withJSONObject: ["car": car], options: [.sortedKeys])) ?? Data()
    }

    public struct Result: Sendable, Equatable { public let sweep: SweepHits; public let plan: PollPlan? }

    public static func parse(_ data: Data, vin: String) throws -> Result {
        guard let m = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            throw PollPlan.Invalid(message: "Home Assistant's answer isn't JSON")
        }
        guard m["ok"] as? Bool == true, let car = m["car"] as? [String: Any] else {
            let why = m["error"] as? String ?? "no car in the answer"
            throw PollPlan.Invalid(message: why == "bad drive id" ? "the integration on HA is too old for sync: update it" : why)
        }
        let keys = (car["sweepHits"] as? [String] ?? []).filter { $0.range(of: "^[0-9A-F]{3}:22[0-9A-F]{4}$", options: .regularExpression) != nil }
        var plan: PollPlan? = nil
        if let tiers = car["pollPlan"] as? [String: Any] {
            let body: [String: Any] = ["format": PollPlan.format, "vin": vin, "tiers": tiers]
            plan = try PollPlan.fromJson(try JSONSerialization.data(withJSONObject: body))
        }
        return Result(sweep: SweepHits(vin: vin, keys: keys), plan: plan)
    }
}
