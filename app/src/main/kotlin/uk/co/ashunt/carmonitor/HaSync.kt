package uk.co.ashunt.carmonitor

import uk.co.ashunt.carmonitor.core.CarSync
import uk.co.ashunt.carmonitor.core.PollPlan
import uk.co.ashunt.carmonitor.core.ProbeResult
import uk.co.ashunt.carmonitor.core.Support
import uk.co.ashunt.carmonitor.core.WebhookUplink

/**
 * Share this car's sweep hits and poll plan with the CarMonitor integration (integration mode only), so the
 * iPhone app gets the DIDs this phone's sweep found and both phones use the same plan. Blocking: call off the
 * main thread. Returns a message for the user.
 */
object HaSync {
    fun run(prefs: Prefs): String {
        if (prefs.connMode != "integration" || !prefs.webhookUrl.startsWith("http")) return "Sync needs the CarMonitor integration connection"
        val vin = prefs.profile()?.vin?.takeIf { it.isNotBlank() } ?: return "No VIN yet: discover first"
        val local = prefs.storedSweep(vin).map { it.key }
        val plan = prefs.pollPlan(vin)
        return try {
            val answer = WebhookUplink.httpAsk(prefs.webhookUrl, CarSync.request(vin, local, plan))
                ?: return "Sync failed: Home Assistant didn't answer (or the integration is too old for sync)"
            val r = CarSync.parse(answer, vin)
            val all = prefs.addSweep(vin, r.sweep.map { ProbeResult(it, Support.SUPPORTED, null, "sweep") })
            val remote = r.plan
            val got = plan == null && remote != null
            if (got && remote != null) PollPlan.save(prefs.pollPlanDir, remote)
            "Synced with Home Assistant: ${all.size} sweep hits" + when {
                remote == null -> ", no poll plan"
                got -> ", poll plan received (${remote.tiers.size} overrides)"
                else -> ", poll plan sent"
            }
        } catch (e: Exception) {
            "Sync failed: ${e.message}"
        }.also { Status.log(it) }
    }
}
