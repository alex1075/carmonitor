package uk.co.ashunt.carmonitor.core

import java.io.File

/**
 * Dependency-free test harness (run with `gradle :core:selfTest`).
 * FakeCx5 simulates an ELM327 on a 2.2 SkyActiv-D PCM with header-on CAN output.
 */
class FakeCx5 : ElmLink {
    var rpm = 0.0
    var speed = 0.0
    var egtPostDpf = 300.0
    var maf = 7.0
    var o2 = 17.5
    var alive = true
    /** ECU answers only the first PID of a multi-PID request (some do). */
    var singlePidOnly = false
    /** Adapter answers "?" to a response count (old clones). */
    var rejectCounts = false
    val sent = mutableListOf<String>()
    private var hdr = "7E0"
    private var pending = ""
    private var pendingOnce = mutableSetOf("22042B")   // first 22042B answers 7F 22 78

    /** request -> positive payload (without the echo) */
    private fun positive(req: String): List<Int>? = when (req) {
        "0100" -> listOf(0x98, 0x3B, 0x80, 0x13)        // 01,04,05,0B,0C,0D,0F,10,11,1C,20 supported
        "0120" -> listOf(0x80, 0x03, 0x00, 0x01)        // 21, 2F (fuel level), 30, 40
        "0140" -> listOf(0x40, 0x00, 0x00, 0x00)        // 42 (VPWR)
        "010C" -> (rpm * 4).toInt().let { listOf(it shr 8, it and 0xFF) }
        "010D" -> listOf(speed.toInt())
        "0110" -> (maf * 100).toInt().let { listOf(it shr 8, it and 0xFF) }   // MAF g/s ×100
        "012F" -> listOf(94)                                                // 36.9 %
        "220451" -> (o2 * 100).toInt().let { listOf(it shr 8, it and 0xFF) } // CX5_OXY %, checked below
        "0105" -> listOf(90 + 40)
        "0142" -> listOf(0x36, 0xB0)                    // 14.0 V
        "0902" -> listOf(0x01) + "JMZXXXXXX00123456".map { it.code }
        "03" -> listOf(0x02, 0x04, 0x01, 0x24, 0xA5)    // P0401, P24A5
        "07" -> listOf(0x00)
        "22042B" -> listOf(0x01, 0x3F)                  // 3.19 with /100
        "2203CB" -> ((egtPostDpf + 40) * 10).toInt().let { listOf(it shr 8, it and 0xFF) }
        "2203F4" -> listOf(0x40)                         // EGT1 = 320 C
        "220435" -> listOf(0x04)                         // oil dilution events
        "220C42" -> listOf(0xBE, 0xEF)                   // hidden DID for the sweep
        else -> null
    }

    private fun frames(id: String, payload: List<Int>): List<String> {
        val out = mutableListOf<String>()
        if (payload.size <= 7) {
            out += id + "%02X".format(payload.size) + payload.joinToString("") { "%02X".format(it) } + "00".repeat(7 - payload.size)
        } else {
            out += id + "%02X%02X".format(0x10 or (payload.size shr 8), payload.size and 0xFF) +
                payload.take(6).joinToString("") { "%02X".format(it) }
            var rest = payload.drop(6); var seq = 1
            while (rest.isNotEmpty()) {
                val chunk = rest.take(7); rest = rest.drop(7)
                out += id + "%02X".format(0x20 or (seq and 0xF)) + chunk.joinToString("") { "%02X".format(it) } + "00".repeat(7 - chunk.size)
                seq++
            }
        }
        return out
    }

    override fun send(line: String) {
        if (!alive) throw java.io.IOException("link lost")
        val c = line.trim().uppercase()
        sent += c
        pending = when {
            c == "ATZ" -> "\r\rELM327 v1.5\r\r"
            c.startsWith("ATSH") -> { hdr = c.substring(4); "OK\r\r" }
            c == "ATRV" -> "14.1V\r\r"
            c.startsWith("AT") -> "OK\r\r"
            rejectCounts && c.length % 2 == 1 -> "?\r\r"
            else -> {
                val c = if (c.length % 2 == 1) c.dropLast(1) else c      // response count: just return sooner
                val rx = Elm327.defaultRx(hdr)!!
                val svc = c.substring(0, 2).toInt(16)
                if (hdr == "7E0" && svc == 1 && c.length > 4) {
                    val pids = c.substring(2).chunked(2).let { if (singlePidOnly) it.take(1) else it }
                    val body = pids.flatMap { pid -> positive("01$pid")?.let { listOf(pid.toInt(16)) + it } ?: emptyList() }
                    pending = if (body.isEmpty()) "NO DATA\r\r" else frames(rx, listOf(0x41) + body).joinToString("\r") + "\r\r"
                    return
                }
                if (hdr != "7E0") "NO DATA\r\r"
                else if (c in pendingOnce) { pendingOnce.remove(c); frames(rx, listOf(0x7F, svc, 0x78)).joinToString("\r") + "\r\r" }
                else {
                    val p = positive(c)
                    if (p != null) {
                        val echo = c.hexToBytes().map { it.toInt() and 0xFF }.toMutableList(); echo[0] = svc + 0x40
                        frames(rx, echo + p).joinToString("\r") + "\r\r"
                    } else if (svc == 0x22) frames(rx, listOf(0x7F, 0x22, 0x31)).joinToString("\r") + "\r\r"
                    else "NO DATA\r\r"
                }
            }
        }
    }

    override fun readUntilPrompt(timeoutMs: Long): String { val p = pending; pending = ""; return p }
    override fun close() {}
}

object SelfTest {
    /** Did this line sent to the adapter ask for [req]? Ignores a response count and finds PIDs in multi-PID requests. */
    private fun asks(line: String, req: String): Boolean {
        if (line.startsWith("AT")) return false
        val b = if (line.length % 2 == 1) line.dropLast(1) else line
        if (b == req) return true
        return req.length == 4 && req.startsWith("01") && b.startsWith("01") && b.substring(2).chunked(2).contains(req.substring(2))
    }
    private var passed = 0
    private val failures = mutableListOf<String>()
    private fun check(cond: Boolean, msg: String) { if (cond) passed++ else failures += msg }
    private fun eq(a: Any?, b: Any?, msg: String) = check(a == b, "$msg: expected <$b> got <$a>")

    private fun assets(): File {
        val candidates = listOf(File("app/src/main/assets"), File("../app/src/main/assets"))
        return candidates.first { it.isDirectory }
    }

    fun library(): SignalSet {
        val a = assets()
        return SignalSet.merge(
            "cx5-diesel",
            SignalSet.parse("SAEJ1979", File(a, "obdb/SAEJ1979.json").readText()),
            SignalSet.parse("fixes", File(a, "overlay/_fixes.json").readText()),
            SignalSet.parse("Mazda-CX-5", File(a, "obdb/Mazda-CX-5.json").readText()),
            SignalSet.parse("overlay", File(a, "overlay/Mazda-CX-5.json").readText()),
        )
    }

    fun guard() {
        // Shared with the iOS app's tests: both guards must give the same verdicts.
        val vec = MiniJson.obj(File("spec/guard-vectors.json").readText())
        for (ok in vec["allowed"].asList()) check(RequestGuard.isAllowed(ok.toString()), "should allow $ok")
        for (bad in vec["refused"].asList()) check(!RequestGuard.isAllowed(bad.toString()), "should refuse '$bad'")
        check(vec["refused"].asList().size >= 30, "guard vectors loaded")
        check(runCatching { MiniJson.parse("[".repeat(100000)) }.exceptionOrNull() is IllegalArgumentException, "deep JSON refused, not a stack overflow")
        val elm = Elm327(FakeCx5())
        var threw = false
        try { elm.request("2E042B01") } catch (_: RequestGuard.Refused) { threw = true }
        check(threw, "Elm327.request must refuse a write")
        threw = false
        try { elm.request("31010203") } catch (_: RequestGuard.Refused) { threw = true }
        check(threw, "Elm327.request must refuse a routine")
    }

    fun parsing() {
        val p = Elm327.parse("010C", "7E804410C1AF8000000\r\r", "7E8")
        check(p is ObdResponse.Positive && p.hex() == "1AF8", "SF positive: $p")
        val n = Elm327.parse("22FFFF", "7E8037F2231000000\r", "7E8")
        eq(n, ObdResponse.Negative(0x22, 0x31), "NRC 31")
        val pend = Elm327.parse("22042B", "7E8037F2278000000\r7E80562042B013F0000\r", "7E8")
        check(pend is ObdResponse.Positive && pend.hex() == "013F", "78 then positive: $pend")
        val vin = Elm327.parse("0902",
            "7E8101449020149424D\r7E82143344B46413630\r7E82231323334353637\r", "7E8")
        check(vin is ObdResponse.Positive && vin.data.size == 18, "multi-frame VIN reassembly: $vin")
        eq(Elm327.parse("010C", "NO DATA\r\r", "7E8"), ObdResponse.NoData, "NO DATA")
        check(Elm327.parse("010C", "?\r\r", "7E8") is ObdResponse.Error, "'?' is an error")
        check(Elm327.parse("010C", "7E904410C1AF8000000\r", "7E8") is ObdResponse.NoData, "other ECU ignored")
        check(Elm327.parse("22042B", "7E80562042C013F0000\r", "7E8") is ObdResponse.Error, "DID echo mismatch")
        check(Elm327.parse("010C", "7E8 04 41 0C 1A F8 00 00 00\r", "7E8") is ObdResponse.Positive, "spaces tolerated")
    }

    fun decoding(lib: SignalSet) {
        eq(Decoder.bits(byteArrayOf(0x1A, 0xF8.toByte()), 0, 16), 0x1AF8L, "bits 16")
        eq(Decoder.bits(byteArrayOf(0x80.toByte()), 0, 1), 1L, "MSB-first bit 0")
        eq(Decoder.bits(byteArrayOf(0x01), 7, 1), 1L, "bit 7 = LSB")
        val (_, rpm) = lib.signal("RPM")!!
        eq((Decoder.decode(rpm, byteArrayOf(0x1A, 0xF8.toByte())) as Decoded.Num).v, 1726.0, "RPM decode")
        val (_, dp) = lib.signal("DPF1_DP")!!
        val neg = Decoder.decode(dp, byteArrayOf(0x07, 0xFF.toByte(), 0x9C.toByte(), 0, 0, 0, 0)) as Decoded.Num
        eq(neg.v, -1.0, "signed DPF dP")
        val (_, typ) = lib.signal("PF_REGEN_TYPE")!!
        eq(Decoder.decode(typ, byteArrayOf(0, 0x02, 0, 0, 0, 0, 0)), Decoded.Text("Active"), "enum map")
        val (_, ect) = lib.signal("ECT")!!
        eq((Decoder.decode(ect, byteArrayOf(130.toByte())) as Decoded.Num).v, 90.0, "ECT offset")
        eq(VehicleProfile.yearFromVin("JMZXXXXXX00123456"), null, "EU VIN has no year code")
        eq(VehicleProfile.yearFromVin("1HGCM82633A004352"), 2003, "US VIN year")
        check(YearFilter(to = 2016, from = 2022).matches(2016) && !YearFilter(to = 2016, from = 2022).matches(2017), "year filter")
        val ov = lib.commands.first { it.key == "7E0:22042B" }
        check(!ov.validated && ov.source == "overlay", "overlay command unvalidated")
        eq(Dtc.parse(byteArrayOf(0x02, 0x04, 0x01, 0x24, 0xA5.toByte())), listOf("P0401", "P24A5"), "DTC parse with count")
        eq(Dtc.parse(byteArrayOf(0x00)), emptyList<String>(), "no DTCs")
        eq(Dtc.parse(byteArrayOf(0xC1.toByte(), 0x23)), listOf("U0123"), "U-code without count")
    }

    fun discovery(lib: SignalSet): VehicleProfile {
        val fake = FakeCx5()
        val elm = Elm327(fake).also { it.init() }
        val prof = Discoverer(elm, lib, DiscoverOptions(yearOverride = 2017,
            sweep = listOf(SweepRange("7E0", 0x0C40, 0x0C44)), delayMs = 0), sleep = {}).run()
        eq(prof.vin, "JMZXXXXXX00123456", "VIN")
        eq(prof.modelYear, 2017, "year override")
        check("0C" in prof.mode01Supported && "42" in prof.mode01Supported, "bitmap parse ${prof.mode01Supported}")
        eq(prof.results["7E0:010C"]?.support, Support.SUPPORTED, "RPM supported")
        eq(prof.results["7E0:017A"]?.support, Support.UNSUPPORTED, "DPF dP not in bitmap")
        eq(prof.results["7E0:22042B"]?.support, Support.SUPPORTED, "soot candidate supported (after 78)")
        eq(prof.results["7E0:220532"]?.support, Support.UNSUPPORTED, "regen distance candidate NRC31")
        eq(prof.sweepHits.map { it.key }, listOf("7E0:220C42"), "sweep hit")
        check(fake.sent.none { it.startsWith("2E") || it.startsWith("31") || it.startsWith("10") || it == "04" },
            "discovery sent nothing but reads")
        check(fake.sent.none { !RequestGuard.isAllowed(it) }, "discovery skipped non-allowlisted services instead of sending them")
        check(prof.results.values.any { it.note?.contains("not allowed") == true }, "skipped services recorded in the profile")
        // Real 2026-11-24 bug: an OBDb entry on header D016 threw at ATSHD016 and aborted discovery in a loop.
        val odd = SignalSet.parse("odd", """{"commands":[{"hdr":"D016","cmd":{"22":"1234"},"freq":1,
            "signals":[{"id":"ODD","path":"x","fmt":{"len":8}}]}]}""")
        val p2 = Discoverer(Elm327(FakeCx5()).also { it.init() }, SignalSet.merge("m", lib, odd),
            DiscoverOptions(yearOverride = 2017, delayMs = 0), sleep = {}).run()
        check(p2.results.values.any { it.note?.startsWith("header D016") == true }, "29-bit/odd header skipped, discovery completed")
        eq(p2.results["7E0:010C"]?.support, Support.SUPPORTED, "discovery carries on past the odd header")
        check(!RequestGuard.routeAllowed("D016", null) && RequestGuard.routeAllowed("7E0", "7E8"), "routeAllowed")
        val again = VehicleProfile.fromJson(prof.toJson())
        eq(again.results.size, prof.results.size, "profile round-trip")
        eq(again.sweepHits, prof.sweepHits, "sweep hits round-trip")
        val named = VehicleProfile.fromJson(prof.copy(vehicleRepo = "Mazda-CX-5", signalsetFile = "default.json").toJson())
        eq(named.vehicleRepo, "Mazda-CX-5", "profile keeps its car (import restores the vehicle)")
        eq(named.signalsetFile, "default.json", "profile keeps its signalset file")
        eq(Wmi.make("JMZKFGW2600608992"), "Mazda", "an old profile's make from its VIN")
        println("discovery: ${prof.results.count { it.value.support == Support.SUPPORTED }} supported / ${prof.results.size} probed")
        return prof
    }

    fun logger(lib: SignalSet, prof: VehicleProfile) {
        val fake = FakeCx5()
        val elm = Elm327(fake).also { it.init() }
        val out = mutableListOf<Triple<String, String, Boolean>>()
        var t = 1_000_000L
        val T = TopicScheme.MAZDA_CX5_LEGACY
        val eng = LoggerEngine(elm, lib, prof, { a, b, c -> out += Triple(a, b, c) }, T,
            LoggerConfig(minGapMs = 0, publishMinIntervalMs = 0), now = { t }, sleep = { t += it })
        eng.announce()
        check(out.any { it.first == T.status && it.second == "online" && it.third }, "status online")
        check(out.any { it.first.startsWith("homeassistant/sensor/mazda_cx5_raw_7e0_22042b") }, "raw candidate discovery")
        check(out.none { it.first.contains("mazda_cx5_rpm/") }, "no discovery for legacy RPM")
        check(out.none { it.first.contains("mazda_cx5_trip_active/") }, "legacy: no engine-entity discovery (YAML owns them)")
        check(out.any { it.first == "homeassistant/sensor/mazda_cx5_ect/config" && it.second.contains("\"identifiers\":[\"mazda_cx5\"]") },
            "extra ECT sensor joins existing device")
        fake.rpm = 820.0; fake.speed = 36.0
        repeat(400) { eng.step(); t += 100 }
        check(eng.tripActive, "trip started")
        check(out.any { it.first == T.tripActive && it.second == "on" }, "trip_active on")
        check(out.any { it.first == "mazda/cx5/rpm" && it.second == "820" }, "legacy rpm topic")
        check(out.any { it.first == "mazda/cx5/speed_kmh" && it.second == "36.0" }, "legacy speed topic")
        check(out.any { it.first == T.dtcCodes && it.second == "P0401,P24A5" }, "DTCs published")
        check(out.any { it.first == T.dtcPending && it.second == "none" }, "pending none")
        check(out.any { it.first == "mazda/cx5/raw/7E0_22042B" && it.second.contains("\"hex\":\"013F\"") }, "raw soot candidate")
        check(out.none { it.first == "mazda/cx5/soot_gL" }, "unvalidated soot NOT on legacy topic")
        check(out.any { it.first == "mazda/cx5/oil_dilution" && it.second == "4" }, "oil dilution from OBDb CX5_OIL_DIL_CNT")
        check(out.any { it.first == "mazda/cx5/egt_post_dpf_c" }.not(), "no validated post-DPF EGT source yet")
        fake.rpm = 0.0; fake.speed = 0.0
        repeat(50) { eng.step(); t += 100 }
        check(!eng.tripActive, "trip ended")
        val last = out.lastOrNull { it.first == T.lastTripDist }
        check(last != null && last.second.toDouble() > 0.1 && last.third, "last trip distance retained: $last")
        check(out.any { it.first == T.lastTripRegen && it.second == "no" }, "no regen this trip")
        check(fake.sent.none { !RequestGuard.isAllowed(it) }, "logger sent only allowed commands")
        // Link loss propagates
        fake.alive = false
        var threw = false
        try { repeat(5) { t += 20_000; eng.step() } } catch (_: java.io.IOException) { threw = true }
        check(threw, "link loss surfaces as IOException")
    }


    /** Same simulated ECU, but treated as a generic OBDb vehicle with its own topics/device. */
    fun genericLogger(lib: SignalSet, prof: VehicleProfile) {
        val fake = FakeCx5()
        val elm = Elm327(fake).also { it.init() }
        val out = mutableListOf<Triple<String, String, Boolean>>()
        var t = 5_000_000L
        val T = TopicScheme.forVehicle(VehicleRef("Toyota-RAV4", "Toyota", "RAV4"))
        eq(T.base, "car/toyota_rav4", "generic topic base")
        eq(T.deviceId, "carmonitor_toyota_rav4", "generic device id")
        val eng = LoggerEngine(elm, lib, prof, { a, b, c -> out += Triple(a, b, c) }, T,
            LoggerConfig(minGapMs = 0, publishMinIntervalMs = 0, publishCandidates = false), now = { t }, sleep = { t += it })
        eng.announce()
        check(out.any { it.first == "homeassistant/binary_sensor/carmonitor_toyota_rav4_trip_active/config" }, "generic trip entity discovery")
        check(out.any { it.first == "homeassistant/sensor/carmonitor_toyota_rav4_rpm/config" }, "generic RPM gets a sensor")
        check(out.none { it.first.startsWith("mazda/") }, "generic never touches mazda/ topics")
        check(out.none { it.first.contains("_raw_") }, "candidates off -> no raw sensors")
        val dtcCfg = out.first { it.first.endsWith("_dtc_codes/config") }.second
        check(!dtcCfg.contains("availability_topic"), "retained DTC sensor has no availability gate")
        fake.rpm = 900.0; fake.speed = 60.0
        repeat(300) { eng.step(); t += 100 }
        check(out.any { it.first == "car/toyota_rav4/sig/RPM" && it.second == "900" }, "generic RPM topic")
        fake.rpm = 0.0
        repeat(30) { eng.step(); t += 100 }
        val last = out.lastOrNull { it.first == "car/toyota_rav4/trip/last_distance_km" }
        check(last != null && last.second.toDouble() > 0.3, "generic last trip in km: $last")
    }

    fun catalog() {
        eq(ObdbCatalog.parseRepoName("Toyota-RAV4"), VehicleRef("Toyota-RAV4", "Toyota", "RAV4"), "repo split")
        eq(ObdbCatalog.parseRepoName("Mercedes-Benz-C-Class"), VehicleRef("Mercedes-Benz-C-Class", "Mercedes Benz", "C Class"), "multi-word make")
        eq(ObdbCatalog.parseRepoName("Mazda")?.isMakeFallback, true, "make fallback repo")
        eq(ObdbCatalog.parseRepoName("SAEJ1979"), null, "generic repo excluded")
        eq(ObdbCatalog.parseRepoName(".github"), null, "dot repo excluded")
        val page = """[{"name":"Mazda-CX-5"},{"name":"Mazda"},{"name":"Toyota-RAV4"},{"name":"SAEJ1979"},{"name":"Old-Car","archived":true},{"name":"obdb.community"}]"""
        val all = ObdbCatalog.parseReposPage(page)
        eq(all.map { it.repo }, listOf("Mazda-CX-5", "Mazda", "Toyota-RAV4"), "repo page parse")
        eq(ObdbCatalog.search(all, "cx 5").map { it.repo }, listOf("Mazda-CX-5"), "search")
        eq(ObdbCatalog.search(all, "", make = "Mazda").map { it.repo }, listOf("Mazda", "Mazda-CX-5"), "search by make, fallback first")
        eq(ObdbCatalog.makeFallbackFor(all[0], all)?.repo, "Mazda", "make fallback lookup")
        val files = ObdbCatalog.parseDirListing("""[{"name":"default.json"},{"name":"2012-2020.json"},{"name":"2017-2018.json"},{"name":"README.md"}]""")
        eq(ObdbCatalog.chooseFile(files, 2017), "2017-2018.json", "narrowest year range wins")
        eq(ObdbCatalog.chooseFile(files, 2014), "2012-2020.json", "year in wider range")
        eq(ObdbCatalog.chooseFile(files, 2023), "default.json", "fallback to default")
        eq(ObdbCatalog.chooseFile(files, null), "default.json", "no year -> default")
        eq(Wmi.make("JMZXXXXXX00123456"), "Mazda", "WMI Mazda")
        eq(Wmi.make("XXX"), null, "unknown WMI")
        val (tt, tc) = HaDiscovery.connectionTest(TopicScheme.forVehicle(VehicleRef("Toyota-RAV4", "Toyota", "RAV4")))
        eq(tt, "homeassistant/sensor/carmonitor_toyota_rav4_connection_test/config", "test sensor topic")
        check(tc.contains("\"state_topic\":\"car/toyota_rav4/test\"") && !tc.contains("availability"), "test sensor config")
        eq(MiniMqtt.REFUSED[5]?.startsWith("not authorised"), true, "CONNACK rc 5 explained")
    }


    fun haRest() {
        val calls = mutableListOf<Pair<String, String>>()
        var code = 200
        val sink = HaRestSink("https://ha.example.org/", "tok", flushMs = 3_600_000, post = { u, tk, b ->
            check(tk == "tok", "bearer token passed"); calls += u to b; code })
        sink.publish("car/x/sig/RPM", "800", false)
        sink.publish("car/x/sig/RPM", "900", false)          // coalesced: latest wins
        sink.publish("car/x/logger/status", "online", true)
        eq(sink.flush(), 2, "two coalesced messages delivered")
        eq(calls[0].first, "https://ha.example.org/api/services/mqtt/publish", "service URL, trailing slash trimmed")
        check(calls[0].second.contains("\"payload\":\"900\""), "latest payload sent")
        check(calls[1].second.contains("\"retain\":true"), "retain flag forwarded")
        check(sink.connected && sink.lastError == null, "healthy after 200s")
        calls.clear(); code = 401
        sink.publish("car/x/dtc/codes", "P0401", true)
        sink.publish("car/x/sig/VSS", "30", false)
        sink.publish("car/x/trip/last_distance_km", "12.0", true)
        eq(sink.flush(), 0, "401 delivers nothing")
        eq(calls.size, 1, "stops after first 401")
        check(!sink.connected && sink.lastError!!.contains("token"), "401 explained: ${sink.lastError}")
        calls.clear(); code = 200
        eq(sink.flush(), 2, "retained messages retried, live one dropped")
        check(calls.none { it.second.contains("sig/VSS") }, "live value not retried")
        eq(HaRestSink.check("https://ha/", "t") { u, _ -> if (u == "https://ha/api/") 200 else 0 }, null, "API check ok")
        check(HaRestSink.check("https://ha", "t") { _, _ -> 401 }!!.contains("401"), "API check 401")
        check(HaRestSink.check("https://ha", "t") { _, _ -> throw java.io.IOException("no route") }!!.startsWith("Can't reach"), "API check unreachable")
        sink.close()
    }


    fun fuel(lib: SignalSet, prof: VehicleProfile) {
        // unit: MAF + standard O2 % estimate on a diesel
        val ft = FuelTracker(FuelType.DIESEL, 56.0, null)
        var vals = mapOf("MAFA" to 7.0, "O2S11_PCT" to 17.5)
        ft.startTrip(); ft.update(0, { vals[it] }, 0.0)
        check(ft.rateLh!! in 0.25..0.45 && ft.source == FuelSource.ESTIMATED_MAF_O2, "idle diesel ≈0.34 L/h: ${ft.rateLh}")
        eq(ft.instantLPer100, null, "no L/100km when stationary")
        vals = mapOf("MAFA" to 30.0, "O2S11_PCT" to 12.0)
        var t = 0L
        repeat(3600) { t += 1000; ft.update(t, { vals[it] }, 90.0) }   // 1 h at 90 km/h
        check(ft.rateLh!! in 3.5..4.2, "cruise ≈3.8 L/h: ${ft.rateLh}")
        check(ft.tripLPer100!! in 3.9..4.6 && kotlin.math.abs(ft.tripLitres - ft.rateLh!!) < 0.05, "trip integration: ${ft.tripLPer100} / ${ft.tripLitres}")
        check(kotlin.math.abs(FuelTracker.mpgUk(5.0) - 56.5) < 0.1, "5 L/100km = 56.5 mpg UK")
        ft.endTrip(); check(ft.longRunLPer100 != null, "long-run average seeded from rate")
        eq(FuelTracker(FuelType.DIESEL, 56.0, null).also { it.update(0, { k -> if (k == "FUEL_RATE") 2.0 else null }, 50.0) }.source, FuelSource.MEASURED, "measured rate preferred")
        val overrun = FuelTracker(FuelType.DIESEL, 56.0, null).also { it.update(0, { k -> mapOf("MAFA" to 20.0, "O2S11_PCT" to 20.7)[k] }, 80.0) }
        eq(overrun.rateLh, 0.0, "overrun fuel cut ≈ 0")
        val bogus = FuelTracker(FuelType.DIESEL, 56.0, null).also { it.update(0, { k -> mapOf("MAFA" to 6.0, "O2S11_PCT" to 60.0, "CX5_OXY" to 60.0)[k] }, 0.0) }
        eq(bogus.source, FuelSource.ESTIMATED_MAF_ASSUMED, "impossible O2 (60 %) rejected, falls back to the assumed lambda")
        check(bogus.rateLh!! in 0.9..1.1, "assumed λ 1.8 at 6 g/s ≈ 1.0 L/h: ${bogus.rateLh}")
        val custom = FuelTracker(FuelType.DIESEL, 56.0, null, assumedLambda = 2.4).also { it.update(0, { k -> mapOf("MAFA" to 6.0)[k] }, 0.0) }
        check(custom.rateLh!! in 0.7..0.8, "assumed λ 2.4 at 6 g/s ≈ 0.75 L/h: ${custom.rateLh}")
        eq(FuelTracker(FuelType.DIESEL, 56.0, null, assumedLambda = null).also { it.update(0, { k -> mapOf("MAFA" to 6.0)[k] }, 0.0) }.rateLh, null, "fallback can be switched off")
        eq(FuelTracker(FuelType.PETROL, 56.0, null).also { it.update(0, { k -> mapOf("MAFA" to 6.0)[k] }, 0.0) }.rateLh, null, "no assumed lambda for petrol")

        // unit: fuel-level mode with fill-to-fill and a refuel between drives
        val lv = FuelTracker(FuelType.DIESEL, 56.0, null)
        var pct = 50.0; var ts = 0L
        fun tick(speed: Double) { ts += 1000; lv.observeLevel { k -> if (k == "FLI") pct else null }; lv.update(ts, { k -> if (k == "FLI") pct else null }, speed) }
        repeat(20) { tick(0.0) }
        lv.startTrip()
        eq(lv.remainingLitres { null }, 28.0, "smoothed remaining 50% of 56 L")
        // 100 km at 100 km/h, burning 6 L (≈10.7 %)
        repeat(3600) { i -> pct = 50.0 - 6.0 / 56.0 * 100 * (i + 1) / 3600; tick(100.0) }
        eq(lv.source, FuelSource.FUEL_LEVEL, "falls back to fuel level")
        check(kotlin.math.abs(lv.tripLitres - 6.0) < 0.3, "trip litres from level ≈6: ${lv.tripLitres}")
        check(lv.fillToFillLPer100!! in 5.5..6.5, "fill-to-fill ≈6 L/100km: ${lv.fillToFillLPer100}")
        lv.endTrip(); check(lv.longRunLPer100!! in 5.5..6.5, "long-run from fill-to-fill")
        val saved = lv.state()
        val next = FuelTracker(FuelType.DIESEL, 56.0, null).also { it.restore(saved) }
        pct = 95.0                                             // refuelled while parked
        repeat(15) { ts += 1000; next.observeLevel { k -> if (k == "FLI") pct else null } }
        check(next.baselineL!! > 50 && next.kmSinceBaseline == 0.0, "refuel between drives resets fill-to-fill: ${next.baselineL}")
        eq(next.longRunLPer100, lv.longRunLPer100, "long-run average survives the refuel")

        // integration: engine publishes fuel topics on a generic scheme (fake CX-5: no usable O2)
        val fake = FakeCx5()
        val elm = Elm327(fake).also { it.init() }
        val out = mutableListOf<Triple<String, String, Boolean>>()
        var now = 9_000_000L
        val T = TopicScheme.forVehicle(VehicleRef("Mazda-CX-5", "Mazda", "CX 5"))
        val prof2 = Discoverer(elm, lib, DiscoverOptions(yearOverride = 2017, delayMs = 0), sleep = {}).run()
        val eng = LoggerEngine(elm, lib, prof2, { a, b, c -> out += Triple(a, b, c) }, T,
            LoggerConfig(minGapMs = 0, publishMinIntervalMs = 0, tankLitres = 56.0, longRunLPer100 = 6.0), now = { now }, sleep = { now += it })
        eng.announce()
        check(out.any { it.first.endsWith("_fuel_range/config") }, "fuel entities announced")
        check(out.any { it.first == T.avgEconomy && it.second == "6.0" }, "long-run average published at start")
        fake.rpm = 1500.0; fake.speed = 90.0; fake.maf = 30.0; fake.o2 = 12.0
        repeat(600) { eng.step(); now += 100 }
        check(eng.tripActive, "fuel trip active")
        check(out.any { it.first == T.fuelRemaining && it.second == "20.6" }, "remaining 36.9% of 56 L = 20.6: " + out.lastOrNull { it.first == T.fuelRemaining })
        check(out.any { it.first == T.fuelRange && it.second == "344" }, "range 20.6 L / 6.0 L/100km = 344 km: " + out.lastOrNull { it.first == T.fuelRange })
        check(out.any { it.first == T.fuelSource && it.second == "fuel_level" }, "CX-5 without usable O2 -> fuel_level source")
        check(out.none { it.first == T.fuelRate }, "no fake fuel rate published")
    }

    fun realCar(lib: SignalSet) {
        // Data from the 2026-11-23 CX-5 idle session
        val (ftc, ft) = lib.signal("FUEL_TIMING")!!
        eq(ftc.source, "fixes", "015D taken from the fixes overlay")
        val v = (Decoder.decode(ft, "6801".hexToBytes()) as Decoded.Num).v
        check(kotlin.math.abs(v - (-1.99)) < 0.05, "fuel timing 0x6801 = -1.99 deg: $v")
        val bogus = Signal("X", "x", null, Fmt(len = 16, div = 128.0, add = -38665.0, min = -210.0, max = 302.0))
        eq(Decoder.decode(bogus, "6801".hexToBytes()), null, "out-of-range value rejected")
        val inj = FuelTracker(FuelType.DIESEL, 58.0, null).also { it.update(0, { k -> mapOf("MZD_INJ_QTY" to 6.1, "RPM" to 798.0)[k] }, 0.0) }
        check(inj.source == FuelSource.INJECTION_QUANTITY && inj.rateLh!! in 0.55..0.62, "6.1 mm3 @ 798 rpm = 0.58 L/h: ${inj.rateLh}")
        check(lib.forYear(2017, includeDebug = true).any { it.key == "7E0:2203F4" }, "debug EGT command probed")
        check(lib.commands.any { it.service == "21" }, "library contains a non-allowlisted service (21)")
        // sweep hits become raw candidates in the logger
        val prof = VehicleProfile("V", 2017, "x", 0, setOf("0C"), mapOf("7E0:010C" to ProbeResult("7E0:010C", Support.SUPPORTED)),
            listOf(ProbeResult("7E0:22044B", Support.SUPPORTED, "003D"), ProbeResult("7E0:220594", Support.SUPPORTED, "46F3")))
        val out = mutableListOf<String>()
        val eng = LoggerEngine(Elm327(FakeCx5()), lib, prof, { t, _, _ -> out += t }, TopicScheme.forVehicle(null), LoggerConfig())
        eng.announce()
        check(out.any { it.contains("_raw_7e0_220594") }, "unidentified sweep hit gets a raw diagnostic sensor")
        check(out.any { it.contains("_raw_7e0_22044b") }, "overlay candidate 044B announced as raw")
        eq(eng.pollCount, 3, "RPM + overlay 044B + sweep 0594 polled")
    }

    fun pollTiers(lib: SignalSet) {
        val fake = FakeCx5(); val elm = Elm327(fake).also { it.init() }
        val prof = Discoverer(elm, lib, DiscoverOptions(yearOverride = 2017, delayMs = 0), sleep = {}).run()
        var now = 5_000_000L
        val eng = LoggerEngine(elm, lib, prof, { _, _, _ -> }, TopicScheme.MAZDA_CX5_LEGACY,
            LoggerConfig(minGapMs = 0, publishMinIntervalMs = 0), now = { now }, sleep = { now += it })
        fake.rpm = 1500.0
        fake.sent.clear()
        repeat(400) { eng.step(); now += 200 }          // ~200 ms per request, like a v1.5 clone
        val rpm = fake.sent.count { asks(it, "010C") }
        val slow = fake.sent.count { asks(it, "2203F4") } // debug EGT DID
        check(rpm >= 4 * slow * 3, "RPM polled far more often than diagnostics: rpm=$rpm slow=$slow")
        check(slow in 1..4, "diagnostic DID polled about once a minute: $slow")
        val (f, m, s) = eng.tierCounts
        check(f in 1..10 && m > 0 && s > 0, "tiers fast=$f medium=$m slow=$s")
    }

    fun noStarvation(lib: SignalSet) {
        // Fast/medium tiers saturated (everything due every 0.5 s): slow diagnostics must still get polled.
        val fake = FakeCx5(); val elm = Elm327(fake).also { it.init() }
        val prof = Discoverer(elm, lib, DiscoverOptions(yearOverride = 2017, delayMs = 0), sleep = {}).run()
        var now = 5_000_000L
        val eng = LoggerEngine(elm, lib, prof, { _, _, _ -> }, TopicScheme.MAZDA_CX5_LEGACY,
            LoggerConfig(minGapMs = 0, publishMinIntervalMs = 0, fastMs = 500, mediumMs = 500), now = { now }, sleep = { now += it })
        fake.rpm = 1500.0
        fake.sent.clear()
        repeat(2000) { eng.step(); now += 200 }        // 400 s on a saturated adapter
        val (f, m, s) = eng.tierCounts
        val distinct = fake.sent.toSet().size
        check(distinct >= f + m + s / 2, "slow tier still reached when saturated: distinct=$distinct of ${f + m + s}")
        check(isExhaustHealth("EGT11") && isExhaustHealth("DPF1_DP") && isExhaustHealth("MZD_SOOT_GL") && !isExhaustHealth("RPM"), "exhaust/DPF ids")
    }

    fun fastPolling(lib: SignalSet) {
        // Guard: multi-PID and response counts are allowed, nothing else loosens.
        for (ok in listOf("010C0D05", "010C0D05100F11", "010C1", "22042B1", "031", "0902")) check(RequestGuard.isAllowed(ok), "allowed: $ok")
        for (bad in listOf("010C0D05100F1104", "0401", "04", "2E04011", "1", "31010203", "010C0", "1001")) check(!RequestGuard.isAllowed(bad), "refused: $bad")
        // Splitting a multi-PID reply (first PID's echo already stripped, as Positive gives it)
        val parts = MultiPid.split(listOf("0C", "0D", "05"), "0C800D2405820000".hexToBytes())
        eq(parts.keys.toList(), listOf("0C", "0D", "05"), "multi-PID split keys")
        eq(parts["0C"]?.toHex(), "0C80", "RPM bytes"); eq(parts["0D"]?.toHex(), "24", "speed byte"); eq(parts["05"]?.toHex(), "82", "ECT byte")
        eq(MultiPid.split(listOf("0C", "0D"), "0C80".hexToBytes()).keys.toList(), listOf("0C"), "ECU answered first PID only")
        // A multi-frame reply cut short is not a reply
        val cut = Elm327.parse("010C0D05100F11", "7E8101241 0C 0C 80 0D 24", "7E8")
        check(cut is ObdResponse.Error && cut.text == "truncated", "truncated multi-frame -> error: $cut")

        // Engine: RPM/speed/coolant go out together, with a response count, every ~0.5 s.
        val fake = FakeCx5(); val elm = Elm327(fake).also { it.init() }
        val prof = Discoverer(elm, lib, DiscoverOptions(yearOverride = 2017, delayMs = 0), sleep = {}).run()
        var now = 5_000_000L
        val out = mutableListOf<Triple<String, String, Boolean>>()
        val eng = LoggerEngine(elm, lib, prof, { tp, pl, r -> out += Triple(tp, pl, r) }, TopicScheme.forVehicle(null),
            LoggerConfig(minGapMs = 0), now = { now }, sleep = { now += it })
        fake.rpm = 1500.0; fake.speed = 36.0
        fake.sent.clear()
        val start = now
        repeat(600) { i -> fake.rpm = 1500.0 + (i % 7); eng.step(); now += 50 }   // 50 ms per request, RPM moving
        fake.rpm = 1500.0; repeat(3) { eng.step(); now += 600 }
        val secs = (now - start) / 1000.0
        val multi = fake.sent.filter { !it.startsWith("AT") && it.startsWith("01") && (if (it.length % 2 == 1) it.length - 1 else it.length) > 4 }
        check(multi.any { asks(it, "010C") && asks(it, "010D") }, "RPM and speed in one request: ${multi.take(3)}")
        check(fake.sent.any { !it.startsWith("AT") && it.length % 2 == 1 }, "single-frame requests use a response count")
        val rpmReqs = fake.sent.count { asks(it, "010C") }
        check(rpmReqs >= secs * 1.6 && rpmReqs <= secs * 2.2, "RPM about every 0.5 s: $rpmReqs in $secs s")
        eq(eng.values["RPM"]?.first?.let { (it as Decoded.Num).v }, 1500.0, "RPM decoded from the multi-PID reply")
        eq(eng.values["VSS"]?.first?.let { (it as Decoded.Num).v }, 36.0, "speed decoded from the multi-PID reply")
        // HA hears RPM at most once a second
        val rpmTopic = TopicScheme.forVehicle(null).signalTopic("RPM")
        val rpmPubs = out.count { it.first == rpmTopic }
        check(rpmPubs <= secs + 1 && rpmPubs >= secs * 0.7, "RPM published to HA about once a second: $rpmPubs in $secs s")
        check(eng.unitCounts.second >= 1, "at least one multi-PID batch")

        // An ECU that ignores extra PIDs: batch dissolves, values keep coming.
        fake.singlePidOnly = true; fake.speed = 50.0
        repeat(400) { eng.step(); now += 50 }
        eq(eng.unitCounts.second, 0, "unreliable batch split back into single requests")
        eq(eng.values["VSS"]?.first?.let { (it as Decoded.Num).v }, 50.0, "speed still read after the split")
        // Token mode has no last-will: fast sensors expire after 60 s, and "online" repeats as a heartbeat.
        val beats = out.count { it.first == TopicScheme.forVehicle(null).status && it.second == "online" }
        eng.announce()
        check(out.any { it.second.contains("\"state_topic\":\"$rpmTopic\"") && it.second.contains("\"expire_after\":60") }, "fast sensors expire after 60 s")
        check(beats >= 2 && beats <= (now - start) / 30_000 + 1, "status heartbeat every 30 s: $beats in ${(now - start) / 1000} s")

        // An adapter that rejects response counts: requests still answer, and counts switch off.
        val f2 = FakeCx5().also { it.rejectCounts = true; it.rpm = 900.0 }
        val e2 = Elm327(f2).also { it.init() }
        repeat(12) { for (r in listOf("010C", "010D", "0105", "0110", "012F", "0142")) e2.request(r) }
        check(!e2.responseCounts, "response counts turned off on an adapter that rejects them")
        check(e2.request("010C") is ObdResponse.Positive, "and requests still answer")
    }

    fun webhook() {
        val dir = java.nio.file.Files.createTempDirectory("cm-hook").toFile()
        var t = 1_795_595_000_000L
        val bodies = mutableListOf<String>()
        var code = 503
        val old = java.io.File(dir, "drive-20261124-160628.csv").apply { writeText("ts_ms,key,signal,value,raw\n$t,7E0:010C,RPM,800,\n") }
        old.setLastModified(1000)
        val up = WebhookUplink("http://x/api/webhook/abc", dir, "car/test", uploadPast = false, now = { t },
            post = { _, b -> bodies += b; code }, ask = { _, _ -> if (code == 200) """{"ok":true,"have":null}""" else null }, worker = false)
        val cur = java.io.File(dir, "drive-20261125-082845.csv")
        cur.writeText("ts_ms,key,signal,value,raw\n$t,7E0:010C,RPM,1500,0BB8\n${t + 1},7E0:22044B,raw,122,007A\n${t + 2},gps,GPS_LAT,55.95,\n${t + 3},7E0:010D,VS")
        up.publish("homeassistant/sensor/test_rpm/config", """{"name":"Engine RPM","state_topic":"car/test/sig/RPM","unit_of_measurement":"rpm","state_class":"measurement","expire_after":60}""", true)
        up.publish("car/test/logger/status", "online", true)
        up.publish("car/test/sig/RPM", "1500", false)
        up.publish("car/test/dtc/codes", "P0401,P24A5", true)
        eq(up.flush(), 0, "webhook down: nothing accepted")
        code = 200
        eq(up.flush(), 2, "after the dropout the backlog goes out: RPM and GPS, not the raw candidate or the half-written line")
        val rich = bodies.last { it.contains("GPS_LAT") }
        java.io.File(System.getProperty("java.io.tmpdir"), "carmonitor-webhook-sample.json").writeText(rich)
        val b = MiniJson.obj(rich)
        eq(b["drive"], "20261125-082845", "drive id from the file name")
        eq(b["status"], "online", "status rides along")
        check((b["defs"] as Map<*, *>).containsKey("RPM"), "names and units from discovery: ${b["defs"]}")
        check(b["rows"].toString().contains("dtc_codes") && b["rows"].toString().contains("P0401,P24A5"), "derived values as rows: ${b["rows"]}")
        check(bodies.none { it.contains("\"800\"") || it.contains(",800]") }, "drives from before the integration aren't sent unless asked")
        eq(up.flush(), 0, "nothing sent twice")
        cur.appendText("S,40,\n")
        bodies.clear()
        eq(up.flush(), 1, "the rest of the half-written line once it is complete")
        check(bodies.size == 1 && !bodies[0].contains("defs"), "accepted names aren't re-sent")
        val past = WebhookUplink("http://x", dir, "car/test", uploadPast = true, post = { _, bb -> bodies += bb; 200 }, ask = { _, _ -> """{"have":null}""" }, worker = false)
        eq(past.pending().map { it.name }, listOf("drive-20261124-160628.csv"), "past drives: only the ones not yet sent")
        eq(past.flush(), 1, "past drive uploaded")
        // A drive HA already has (same date-time id, its newest row stored): marked sent, not re-sent.
        java.io.File(dir, ".sent").delete()
        bodies.clear()
        val again = WebhookUplink("http://x", dir, "car/test", uploadPast = true, post = { _, bb -> bodies += bb; 200 },
            ask = { _, bb -> if (bb.contains("20261124-160628")) """{"have":{"start":$t,"end":$t}}""" else """{"have":{"start":$t,"end":${t + 1}}}""" }, worker = false)
        again.flush()
        check(bodies.none { it.contains("20261124-160628") }, "a drive HA already has isn't sent again")
        check(bodies.any { it.contains("20261125-082845") && it.contains("GPS_LAT") }, "a drive HA only partly has is sent (HA drops the duplicate rows)")
        dir.deleteRecursively()
    }

fun pollPlan(lib: SignalSet) {
        val text = """{"format":"carmonitor-pollplan-1","vin":"JMZXXXXXX00123456","tiers":{
            "7E0:22042B":"fast","7e0:2203cb":"fast","7E0:2203F4":"fast","7E0:220435":"medium","7E0:220C42":"medium","7E0:22FFFF":"slow"}}"""
        val plan = PollPlan.fromJson(text)
        eq(plan.vin, "JMZXXXXXX00123456", "plan VIN")
        eq(plan.tiers["7E0:2203CB"], 2, "plan keys upper-cased")
        eq(plan.tiers["7E0:220435"], 1, "plan medium")
        eq(PollPlan.fromJson(plan.toJson()), plan, "plan round-trip")
        for (bad in listOf("[]", """{"format":"carmonitor-profile-3","vin":"X","tiers":{}}""",
            """{"format":"carmonitor-pollplan-1","tiers":{}}""", """{"format":"carmonitor-pollplan-1","vin":"X"}""",
            """{"format":"carmonitor-pollplan-1","vin":"X","tiers":{"7E0:22042B":"turbo"}}""",
            """{"format":"carmonitor-pollplan-1","vin":"X","tiers":{"RPM":"fast"}}""")) {
            check(try { PollPlan.fromJson(bad); false } catch (_: IllegalArgumentException) { true }, "plan rejected: $bad")
        }

        val fake = FakeCx5(); val elm = Elm327(fake).also { it.init() }
        val prof = Discoverer(elm, lib, DiscoverOptions(yearOverride = 2017, sweep = listOf(SweepRange("7E0", 0x0C40, 0x0C44)), delayMs = 0), sleep = {}).run()
        var now = 5_000_000L
        val logs = mutableListOf<String>()
        val sweepRaw = mutableListOf<String>()
        fun engine(cfg: LoggerConfig, p: VehicleProfile = prof, e: Elm327 = elm) = LoggerEngine(e, lib, p, { _, _, _ -> }, TopicScheme.forVehicle(null), cfg,
            csv = { _, k, _, _, raw -> if (k == "7E0:220C42") sweepRaw += raw }, now = { now }, sleep = { now += it }, log = { logs += it })
        eq(engine(LoggerConfig(minGapMs = 0)).tierOf("7E0:220C42"), 0, "sweep hit slow without a plan")
        logs.clear()
        val eng = engine(LoggerConfig(minGapMs = 0, pollPlan = plan.tiers, slots = true))
        eq(eng.tierOf("7E0:220C42"), 1, "plan overrides the sweep hit's forced slow tier")
        eq(eng.tierOf("7E0:22042B"), 2, "plan makes a Mode 22 DID fast")
        eq(eng.tierOf("7E0:22FFFF"), null, "unknown plan key not polled")
        eq(logs.count { it.contains("ignoring 1 keys") && it.contains("7E0:22FFFF") }, 1, "unknown key logged once")
        check(logs.any { it.contains("overrides") && it.contains("7E0:22042B fast") && it.contains("7E0:220C42 medium") }, "overrides logged with tiers: $logs")
        check(logs.any { it.startsWith("poll mode slots 3/2/1") }, "slots mode logged at start: $logs")

        // Slots 3/2/1: over 60 picks (10 rounds), 30 fast, 20 medium, 10 slow, each tier's items in turn.
        fake.rpm = 1500.0
        val byTier = IntArray(3); val byKey = HashMap<Int, HashMap<String, Int>>()
        repeat(60) { eng.step(); now += 50; eng.lastPick?.let { (k, t) -> byTier[t]++; byKey.getOrPut(t) { HashMap() }.merge(k, 1, Int::plus) } }
        eq(byTier.toList(), listOf(10, 20, 30), "slow/medium/fast picks over 60")
        for ((t, m) in byKey) check(m.values.max() - m.values.min() <= 1, "tier $t items rotate evenly: $m")
        check(byKey[2]!!.keys.any { it.startsWith("7E0:01") && it.length > 8 }, "a multi-PID batch takes one fast slot: ${byKey[2]!!.keys}")
        check(sweepRaw.isNotEmpty() && sweepRaw.all { it == "BEEF" }, "CSV keeps raw bytes of the polled sweep DID: $sweepRaw")
        now += 61_000; eng.step()
        check(logs.any { it.startsWith("tiers: fast") && it.contains("slots, every") }, "per-tier effective interval logged each minute: ${logs.takeLast(2)}")

        // Auto mode is untouched by the slot settings and by plan keys this car doesn't poll.
        fun autoRun(cfg: LoggerConfig): List<String> {
            val f = FakeCx5().also { it.rpm = 1500.0 }; val e = Elm327(f).also { it.init() }
            now = 9_000_000L
            val x = engine(cfg, e = e)
            f.sent.clear()
            repeat(300) { x.step(); now += 200 }
            return f.sent.toList()
        }
        eq(autoRun(LoggerConfig(minGapMs = 0, fastSlots = 1, mediumSlots = 3, pollPlan = mapOf("7E0:22FFFF" to 2))),
            autoRun(LoggerConfig(minGapMs = 0)), "auto mode: same requests in the same order")

        // The plan lives in its own per-VIN file: re-importing (or re-discovering) a profile leaves it alone.
        val dir = File(System.getProperty("java.io.tmpdir"), "cm-pollplan-" + System.nanoTime())
        PollPlan.save(dir, plan)
        val reimported = VehicleProfile.fromJson(prof.toJson())
        check(!prof.toJson().contains("pollplan"), "profile JSON carries no poll plan")
        eq(PollPlan.load(dir, reimported.vin!!), plan, "plan survives profile re-import")
        eq(engine(LoggerConfig(pollPlan = PollPlan.load(dir, reimported.vin!!)!!.tiers), reimported).tierOf("7E0:220C42"), 1,
            "re-imported profile still gets the plan's tiers")
        eq(PollPlan.load(dir, "OTHERVIN"), null, "no plan for another car")
        dir.deleteRecursively()
    }

    fun sweepStore() {
        val a = listOf(ProbeResult("7E0:220308", Support.SUPPORTED, "037A"), ProbeResult("7E0:22044B", Support.SUPPORTED, "003D"))
        val b = listOf(ProbeResult("7E0:22044B", Support.SUPPORTED, "0042"), ProbeResult("7E0:220594", Support.SUPPORTED, "46F3"))
        val m = SweepHits.merge(a, b)
        eq(m.map { it.key }, listOf("7E0:220308", "7E0:22044B", "7E0:220594"), "sweep union, sorted")
        eq(m.first { it.key == "7E0:22044B" }.rawHex, "0042", "newer raw wins")
        eq(SweepHits.fromJson(SweepHits.toJson("VIN", m)), m, "sweep store round-trip")
        eq(SweepHits.merge(m, emptyList()).size, 3, "an empty new sweep never erases stored hits")
    }

    fun units() {
        val imp = Units(imperialSpeed = true, gallons = true, fahrenheit = true)
        eq(Units.fmt(imp.speed(46.0)), "29", "46 km/h = 29 mph")
        eq(Units.fmt(imp.temp(83.0)), "181", "83 C = 181 F")
        eq(Units.fmt(imp.volume(21.4), 1), "4.7", "21.4 L = 4.7 UK gal")
        eq(Units.fmt(imp.economy(6.0), 1), "47.1", "6 L/100 km = 47.1 UK mpg")
        eq(Units.fmt(Units().speed(46.0)), "46", "metric passthrough")
        eq(Units.fmt(1614.0), "1,614", "thousands separator")
        eq(Units.fmt(null), "—", "missing value")
    }

    fun gps() {
        // Edinburgh Waverley -> Haymarket is ~1.9 km as the crow flies
        val a = Fix(0, 55.9521, -3.1893); val b = Fix(1, 55.9458, -3.2184)
        check(Geo.haversineKm(a, b) in 1.8..2.0, "haversine Waverley-Haymarket ~1.9 km: ${Geo.haversineKm(a, b)}")
        val odo = GpsOdometer()
        val t0 = 1_000_000L
        odo.add(Fix(t0, 55.9521, -3.1893, accM = 5.0))
        odo.add(Fix(t0 + 1000, 55.95211, -3.18931, accM = 5.0))                 // ~1 m jitter: ignored
        odo.add(Fix(t0 + 2000, 56.5, -3.0, accM = 5.0))                          // 60 km in 1 s: rejected
        odo.add(Fix(t0 + 3000, 55.9521, -3.1893, accM = 80.0))                  // poor accuracy: rejected
        odo.add(Fix(t0 + 180_000, 55.9458, -3.2184, accM = 5.0))                // 1.9 km in 3 min: counted
        check(odo.km in 1.8..2.0, "odometer counts only the real move: ${odo.km}")
        val sw = java.io.StringWriter()
        GpxWriter(sw, "Drive & test").apply { point(Fix(0, 55.95, -3.19, altM = 50.0)); close() }
        check(sw.toString().contains("<trkpt lat=\"55.9500000\" lon=\"-3.1900000\"><ele>50.0</ele><time>1970-01-01T00:00:00Z</time></trkpt>") &&
            sw.toString().contains("Drive &amp; test") && sw.toString().trimEnd().endsWith("</gpx>"), "GPX track")
        val ents = GpsHa.entities(TopicScheme.forVehicle(null))
        check(ents[0].first.startsWith("homeassistant/device_tracker/") && ents[0].second.contains("\"source_type\":\"gps\""), "HA device tracker")
        check(GpsHa.locationPayload(Fix(0, 55.95, -3.19, accM = 4.0)).contains("\"latitude\":55.95"), "location payload")
    }

    fun fuelType() {
        eq(FuelTypes.fromJ1979("DSL"), FuelType.DIESEL, "0151 DSL = diesel (real CX-5)")
        eq(FuelTypes.fromJ1979("GAS"), FuelType.PETROL, "0151 GAS = petrol")
        eq(FuelTypes.fromJ1979("ELEC"), null, "electric -> unknown")
    }

    fun json() {
        val s = """{"a":[1,2.5,-3e2,"x\"yé"],"b":{"c":null,"d":true}}"""
        val o = MiniJson.obj(s)
        eq(o["a"].asList()[1], 2.5, "json double")
        eq(o["a"].asList()[3], "x\"yé", "json string escapes")
        eq(MiniJson.write(MiniJson.obj(MiniJson.write(o))), MiniJson.write(o), "json round-trip")
    }


    /** BLE serial adapters: layout picking and the notify/write link, with a tiny adapter that answers in small pieces. */
    fun ble() {
        eq(BleSerial.short("0000FFF0-0000-1000-8000-00805f9b34fb"), "FFF0", "base UUID shortened")
        eq(BleSerial.short("6e400001-b5a3-f393-e0a9-e50e24dcca9e"), "6E400001-B5A3-F393-E0A9-E50E24DCCA9E", "vendor UUID kept")
        fun c(u: String, n: Boolean = false, w: Boolean = false, wn: Boolean = false) = BleChar("0000$u-0000-1000-8000-00805f9b34fb", n, w, wn)
        val vgate = BleService("0000FFF0-0000-1000-8000-00805f9b34fb", listOf(c("FFF1", n = true), c("FFF2", wn = true), c("FFEA", n = true)))
        val hm10 = BleService("0000ffe0-0000-1000-8000-00805f9b34fb", listOf(c("FFE1", n = true, wn = true)))
        val battery = BleService("0000180F-0000-1000-8000-00805f9b34fb", listOf(c("2A19", n = true)))
        val p1 = BleSerial.pick(listOf(battery, vgate))
        check(p1 != null && p1.service == "FFF0" && BleSerial.short(p1.notify.uuid) == "FFF1" && BleSerial.short(p1.write.uuid) == "FFF2", "FFF0 layout picked: $p1")
        val p2 = BleSerial.pick(listOf(hm10))
        check(p2 != null && p2.service == "FFE0" && p2.notify == p2.write, "FFE0 layout: one characteristic for both: $p2")
        val odd = BleService("6e400001-b5a3-f393-e0a9-e50e24dcca9e", listOf(
            BleChar("6e400003-b5a3-f393-e0a9-e50e24dcca9e", true, false, false), BleChar("6e400002-b5a3-f393-e0a9-e50e24dcca9e", false, true, false)))
        check(BleSerial.pick(listOf(battery, odd))?.write?.uuid == "6e400002-b5a3-f393-e0a9-e50e24dcca9e", "unknown clone: any notify + write pair")
        check(BleSerial.pick(listOf(battery)) == null, "no serial service -> null")
        check(BleSerial.pick(listOf(BleService("0000FFF0-0000-1000-8000-00805f9b34fb", listOf(c("FFF1", n = true))))) == null, "notify without a write characteristic is not serial")
        eq(BleSerial.chunkSize(23), 20, "default MTU writes 20 bytes"); eq(BleSerial.chunkSize(247), 244, "big MTU writes MTU-3")
        check(BleSerial.looksLikeObd("OBDII") && BleSerial.looksLikeObd("vLinker MC") && !BleSerial.looksLikeObd("JBL Flip") && !BleSerial.looksLikeObd(null), "name sort")

        // An adapter that collects a command up to CR and answers in 5-byte notifications, like a clone behind a small MTU.
        lateinit var link: NotifyLink
        val written = mutableListOf<ByteArray>()
        val cmd = StringBuilder()
        fun reply(text: String) { text.toByteArray().toList().chunked(5).forEach { link.onData(it.toByteArray()) } }
        link = NotifyLink({ 8 }) { chunk ->
            written += chunk
            for (b in chunk) {
                if (b.toInt() != '\r'.code) { cmd.append(b.toInt().toChar()); continue }
                val line = cmd.toString(); cmd.clear()
                reply(when {
                    line == "ATZ" -> "\r\rELM327 v1.5\r\r>"
                    line.startsWith("AT") -> "OK\r\r>"
                    line == "010C" -> "7E8 04 41 0C 1A F8\r\r>"
                    else -> "?\r\r>"
                })
            }
        }
        val elm = Elm327(link)
        elm.init()
        eq(elm.adapterId, "ELM327 v1.5", "ATZ banner reassembled from 5-byte notifications")
        eq(elm.adapterWarnings, emptyList<String>(), "init over BLE: no rejected AT commands")
        val r = elm.request("010C")
        check(r is ObdResponse.Positive && r.hex() == "1AF8", "request over BLE link: $r")
        check(written.all { it.size <= 8 }, "no write longer than the chunk size: ${written.maxOf { it.size }}")
        check(written.any { it.size == 8 }, "a long command is split, not truncated")
        val full = written.joinToString("") { String(it) }
        check(full.contains("ATSP6\r") && full.contains("010C\r"), "split writes reassemble to the full commands: ${full.take(60)}")

        // Link loss: the next send and the next read both throw instead of hanging.
        link.fail(java.io.IOException("adapter disconnected (GATT status 8)"))
        var threw = false
        try { link.send("ATRV") } catch (e: java.io.IOException) { threw = e.message!!.contains("status 8") }
        check(threw, "send after link loss throws the cause")
        threw = false
        try { link.readUntilPrompt(50) } catch (_: java.io.IOException) { threw = true }
        check(threw, "read after link loss throws")
        val empty = NotifyLink { }
        eq(empty.readUntilPrompt(20), "", "timeout with nothing received returns empty")
        empty.onData("OK\r>".toByteArray()); empty.onData("later".toByteArray())
        eq(empty.readUntilPrompt(20), "OK\r", "stops at the prompt and keeps the rest for the next read")
        empty.close()
        threw = false
        try { empty.send("ATZ") } catch (_: java.io.IOException) { threw = true }
        check(threw, "closed link refuses sends")
    }

    fun carSync() {
        val vin = "JMZKFGW2600608992"
        val req = MiniJson.obj(CarSync.request(vin, listOf("7E0:22DAAA", "7E0:1902"), PollPlan(vin, mapOf("7E0:22DAAA" to 2))))
        val car = req["car"] as Map<*, *>
        eq(car["vin"], vin, "sync request VIN")
        eq(car["sweepHits"], listOf("7E0:22DAAA"), "only Mode 22 sweep keys sent")
        eq((car["pollPlan"] as Map<*, *>)["7E0:22DAAA"], "fast", "plan sent by tier name")
        check("pollPlan" !in (MiniJson.obj(CarSync.request(vin, emptyList(), null))["car"] as Map<*, *>), "no plan key without a plan")
        val r = CarSync.parse("""{"ok":true,"car":{"vin":"$vin","sweepHits":["7E0:22DAAA","7E0:22F40D","junk"],"pollPlan":{"7E0:22DAAA":"medium"}}}""", vin)
        eq(r.sweep, listOf("7E0:22DAAA", "7E0:22F40D"), "sweep hits from HA")
        eq(r.plan?.tiers, mapOf("7E0:22DAAA" to 1), "plan from HA")
        eq(CarSync.parse("""{"ok":true,"car":{"vin":"$vin","sweepHits":[],"pollPlan":null}}""", vin).plan, null, "null plan")
        val old = try { CarSync.parse("""{"ok":false,"error":"bad drive id"}""", vin); "" } catch (e: IllegalArgumentException) { e.message ?: "" }
        check(old.contains("too old"), "old integration explained: $old")
    }

    @JvmStatic
    fun main(args: Array<String>) {
        json(); guard(); parsing(); ble()
        val lib = library()
        println("library: ${lib.commands.size} commands, ${lib.commands.sumOf { it.signals.size }} signals")
        decoding(lib)
        val prof = discovery(lib)
        logger(lib, prof)
        genericLogger(lib, prof)
        catalog()
        haRest()
        fuel(lib, prof)
        realCar(lib)
        fuelType()
        pollTiers(lib)
        noStarvation(lib)
        fastPolling(lib)
        sweepStore()
        pollPlan(lib)
        carSync()
        units()
        gps()
        webhook()
        eq(Elm327(FakeCx5()).also { it.init() }.adapterWarnings, emptyList<String>(), "good adapter -> no warnings")
        System.getenv("MQTT_TEST_PORT")?.toIntOrNull()?.let { port ->
            val m = MiniMqtt("127.0.0.1", port, "selftest", "user", "pa55", keepAliveSec = 2,
                will = TopicScheme.MAZDA_CX5_LEGACY.status to "offline")
            m.connect()
            check(m.connected, "mqtt connected")
            m.publish(TopicScheme.MAZDA_CX5_LEGACY.status, "online", retain = true)
            m.publish("mazda/cx5/rpm", "820")
            m.publish("homeassistant/sensor/x/config", "{\"k\":\"" + "v".repeat(300) + "\"}", retain = true)
            Thread.sleep(2500)   // let a PINGREQ go out
            check(m.connected, "still connected after keep-alive")
            m.close()
        }
        println("passed: $passed, failed: ${failures.size}")
        failures.forEach { println("  FAIL $it") }
        if (failures.isNotEmpty()) kotlin.system.exitProcess(1)
    }
}
