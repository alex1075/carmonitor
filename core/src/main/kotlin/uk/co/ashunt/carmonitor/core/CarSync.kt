package uk.co.ashunt.carmonitor.core

/**
 * Car sync with the Home Assistant integration, over the same webhook as the drives: send what this phone knows
 * about the car, get back HA's merge. Sweep hits are a union (HA also counts SWEEP_* signals it already has); a
 * poll plan sent replaces HA's, and a phone without one receives HA's. Shared with the iPhone app (CarSync.swift).
 */
object CarSync {
    private val SWEEP_KEY = Regex("^[0-9A-F]{3}:22[0-9A-F]{4}$")

    fun request(vin: String, sweep: List<String>, plan: PollPlan?): String {
        val car = linkedMapOf<String, Any?>("vin" to vin, "sweepHits" to sweep.filter { SWEEP_KEY.matches(it) }.sorted())
        if (plan != null) car["pollPlan"] = plan.tiers.toSortedMap().mapValues { PollPlan.NAMES[it.value] }
        return MiniJson.write(linkedMapOf("car" to car))
    }

    data class Result(val sweep: List<String>, val plan: PollPlan?)

    /** Throws IllegalArgumentException with a message the user can act on. */
    fun parse(json: String, vin: String): Result {
        val m = try { MiniJson.obj(json) } catch (e: Exception) { throw IllegalArgumentException("Home Assistant's answer isn't JSON") }
        val car = m["car"] as? Map<*, *>
        if (m["ok"] != true || car == null) {
            val why = m["error"] as? String ?: "no car in the answer"
            throw IllegalArgumentException(if (why == "bad drive id") "the integration on HA is too old for sync: update it" else why)
        }
        val sweep = car["sweepHits"].asList().map { it.toString() }.filter { SWEEP_KEY.matches(it) }
        val tiers = car["pollPlan"] as? Map<*, *>
        val plan = tiers?.let {
            PollPlan.fromJson(MiniJson.write(linkedMapOf("format" to PollPlan.FORMAT, "vin" to vin, "tiers" to it.mapKeys { k -> k.key.toString() })))
        }
        return Result(sweep, plan)
    }
}
