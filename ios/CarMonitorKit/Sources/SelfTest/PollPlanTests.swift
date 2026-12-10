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
