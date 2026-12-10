import Foundation
import CarMonitorKit

func pollPlanTests() async throws {
    // Same file shape the Android app exports.
    let json = #"{"format":"carmonitor-pollplan-1","vin":"JMZKFGW2600608992","tiers":{"7e0:22daaa":"fast","7E0:22044B":"slow"}}"#
    let plan = try PollPlan.fromJson(Data(json.utf8))
    eq(plan.vin, "JMZKFGW2600608992", "plan VIN")
    eq(plan.tiers["7E0:22DAAA"], 2, "keys upper-cased, fast = 2")
    eq(plan.tiers["7E0:22044B"], 0, "slow = 0")
    eq(try PollPlan.fromJson(plan.toJson()), plan, "round trip")

    func refuses(_ s: String, _ what: String) {
        do { _ = try PollPlan.fromJson(Data(s.utf8)); check(false, "accepted \(what)") } catch { check(error is PollPlan.Invalid, "\(what): \(error)") }
    }
    refuses(#"{"vin":"X","tiers":{}}"#, "missing format")
    refuses(#"{"format":"carmonitor-pollplan-1","tiers":{}}"#, "missing VIN")
    refuses(#"{"format":"carmonitor-pollplan-1","vin":"X","tiers":{"22DAAA":"fast"}}"#, "key without header")
    refuses(#"{"format":"carmonitor-pollplan-1","vin":"X","tiers":{"7E0:22DAAA":"turbo"}}"#, "unknown tier")

    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("cm-plan-" + UUID().uuidString)
    try plan.save(dir: dir)
    eq(PollPlan.load(dir: dir, vin: plan.vin), plan, "saved and loaded per VIN")
    check(PollPlan.load(dir: dir, vin: "OTHER") == nil, "no plan for another VIN")
    try? FileManager.default.removeItem(at: dir)

    // The plan overrides the built-in tier.
    let set = try SignalSet.parse(name: "o", json: Data(#"{"commands":[{"hdr":"7E0","cmd":{"22":"DAAA"},"freq":60,"signals":[{"id":"X","fmt":{"len":8}}]}]}"#.utf8))
    let c = set.commands[0]
    eq(Logger.tier(c), 0, "built-in tier: slow")
    eq(Logger.tier(c, plan: plan.tiers), 2, "plan tier: fast")
    eq(HaDefs.defs(for: [c], plan: plan.tiers)["X"]?.expire, 60, "HA expiry follows the plan tier")

    // VIN from a 09 02 reply, with and without the item count byte.
    let vin = "JMZKFGW2600608992"
    eq(Vin.parse(Data([1] + Array(vin.utf8))), vin, "VIN with count byte")
    eq(Vin.parse(Data(vin.utf8)), vin, "VIN without count byte")
    eq(Vin.parse(Data("SHORT".utf8)), nil, "not a VIN")
    eq(Catalog.makeFromVin(vin), "Mazda", "make from WMI")
}

func slotTests() async throws {
    eq(Logger.pattern(.init(fast: 3, medium: 2)), [2, 1, 0, 2, 1, 2], "3/2/1 spread")
    eq(Logger.pattern(.init(fast: 1, medium: 2)), [2, 1, 0, 1, 0, 0], "1/2/3 spread")
    eq(Logger.pattern(.init(fast: 6, medium: 6)), [2, 1, 0, 2, 2, 2], "clamped: always one medium and one slow")

    // In slots mode the scheduler ignores due times and cycles the tiers by the pattern.
    let lib = try SignalSet.parse(name: "SAEJ1979", json: try repoFile("app/src/main/assets/obdb/SAEJ1979.json"))
    let raw = try SignalSet.parse(name: "o", json: Data(#"{"commands":[{"hdr":"7E0","cmd":{"22":"042B"},"freq":5,"validated":false,"signals":[{"id":"CAND","fmt":{"len":16}}]}]}"#.utf8))
    let cmds = lib.commands.filter { $0.request == "010C" } + raw.commands
    let fake = FakeEcu()
    let elm = Elm327(transport: fake)
    try await elm.initialise()
    let logger = Logger(elm: elm, commands: cmds, csv: nil, slots: .init(fast: 3, medium: 2), onValue: { _, _, _ in })
    await logger.use(supported: cmds.map { $0.key })
    let before = fake.sent.count
    for _ in 0..<6 { _ = try await logger.step(force: false) }
    let sent = fake.sent[before...].filter { !$0.hasPrefix("AT") }
    eq(sent.count, 6, "every slot polls something, due or not")
    // Medium is empty, so its two slots go to fast (as on Android): 5 fast, 1 slow per round.
    eq(sent.filter { $0.hasPrefix("010C") }.count, 5, "fast PID gets its slots plus the empty medium tier's: \(sent)")
    eq(sent.filter { $0.hasPrefix("22042B") }.count, 1, "slow DID gets one slot per round")
}

func sweepTests() async throws {
    let profile = #"{"format":"carmonitor-profile-3","vin":"JMZKFGW2600608992","modelYear":2019,"results":[{"key":"7E0:010C","support":"SUPPORTED"},{"key":"7E0:0105","support":"NO_RESPONSE"}],"sweepHits":[{"key":"7E0:22DAAA","raw":"0102"},{"key":"7e0:22daab"},{"key":"7E0:1902"}]}"#
    let h = try SweepHits.fromJson(Data(profile.utf8))
    eq(h.vin, "JMZKFGW2600608992", "sweep VIN")
    eq(h.keys, ["7E0:22DAAA", "7E0:22DAAB"], "only 22 DIDs kept, upper-cased")
    eq(h.supported, ["7E0:010C"], "supported discovery results")
    eq(h.modelYear, 2019, "model year")
    do { _ = try SweepHits.fromJson(Data(#"{"format":"carmonitor-pollplan-1","vin":"X","tiers":{}}"#.utf8)); check(false, "poll plan accepted as profile") }
    catch { check("\(error)".contains("poll plan"), "poll plan refused with a pointer") }

    let cmds = SweepHits.commands(h.keys, except: ["7E0:22DAAB"])
    eq(cmds.map { $0.key }, ["7E0:22DAAA"], "known DIDs not duplicated")
    eq(cmds.first?.rax, "7E8", "reply header")
    eq(cmds.first.map { Logger.tier($0) }, 0, "sweep candidates are slow by default")
    eq(cmds.first.map { Logger.tier($0, plan: ["7E0:22DAAA": 2]) }, 2, "a poll plan can make them fast")
    check(cmds.allSatisfy { RequestGuard.isAllowed($0.request) }, "sweep requests are read-only")

    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("cm-sweep-" + UUID().uuidString)
    _ = try h.merged(into: dir)
    let both = try SweepHits(vin: h.vin, keys: ["7E0:22F40D"]).merged(into: dir)
    eq(both.keys, ["7E0:22DAAA", "7E0:22DAAB", "7E0:22F40D"], "per-VIN hits only grow")
    try? FileManager.default.removeItem(at: dir)
}

func carSyncTests() async throws {
    let vin = "JMZKFGW2600608992"
    let req = CarSync.request(vin: vin, sweep: ["7E0:22DAAA"], plan: PollPlan(vin: vin, tiers: ["7E0:22DAAA": 2]))
    let body = try JSONSerialization.jsonObject(with: req) as? [String: Any]
    let car = body?["car"] as? [String: Any]
    eq(car?["vin"] as? String, vin, "sync request VIN")
    eq((car?["pollPlan"] as? [String: String])?["7E0:22DAAA"], "fast", "plan sent by tier name")
    check((try JSONSerialization.jsonObject(with: CarSync.request(vin: vin, sweep: [], plan: nil)) as? [String: [String: Any]])?["car"]?["pollPlan"] == nil,
          "no plan key without a plan")

    let ans = #"{"ok":true,"car":{"vin":"JMZKFGW2600608992","sweepHits":["7E0:22DAAA","7E0:22F40D","junk"],"pollPlan":{"7E0:22DAAA":"medium"}}}"#
    let r = try CarSync.parse(Data(ans.utf8), vin: vin)
    eq(r.sweep.keys, ["7E0:22DAAA", "7E0:22F40D"], "sweep hits from HA")
    eq(r.plan?.tiers, ["7E0:22DAAA": 1], "plan from HA")
    eq(try CarSync.parse(Data(#"{"ok":true,"car":{"vin":"X","sweepHits":[],"pollPlan":null}}"#.utf8), vin: vin).plan, nil, "null plan")
    do { _ = try CarSync.parse(Data(#"{"ok":false,"error":"bad drive id"}"#.utf8), vin: vin); check(false, "old integration accepted") }
    catch { check("\(error)".contains("too old"), "old integration explained: \(error)") }
}
