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
