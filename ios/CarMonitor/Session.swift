import Foundation
import CoreLocation
import CarMonitorKit

/// The logger's life cycle: wait for the adapter, initialise it, poll the car into the drive CSV, upload to
/// the CarMonitor integration, and go back to waiting when the car switches off. Same shape as the Android service.
@MainActor
final class Session: ObservableObject {
    struct Live: Identifiable {
        let id: String, name: String, value: String, unit: String, key: String
        let number: Double?
        let at: Date
        var text: String { unit.isEmpty ? value : value + " " + unit }
    }
    /// The drive in progress, for the dashboard. Distance is integrated from the car's speed.
    struct Trip { var started: Date?; var km = 0.0; var lastSpeed: (Double, Date)? }
    /// Fuel and DPF figures for the dashboard (FuelTracker, as the Android app's DashSnapshot). Metric.
    struct Dash { var remainingL: Double?; var rangeKm: Double?; var tripLPer100: Double?; var avgLPer100: Double?; var regen = false }

    @Published var state = "Stopped"
    @Published var running = false
    @Published var connected = false
    @Published var unsent = 0
    @Published var live: [String: Live] = [:]
    @Published var logLines: [String] = []
    @Published var found: [BleLink.Found] = []
    @Published var trip = Trip()
    @Published var dash = Dash()
    private var fuel: FuelTracker?
    /// Signals of validated commands: only these feed fuel and regen, so an unconfirmed candidate can't skew them.
    private var validatedIds: Set<String> = []
    @Published var tiers = ""
    @Published var busy = ""
    /// Tier each polled command key is on this drive (after the poll plan), for the Live tab.
    @Published var tierOf: [String: Int] = [:]
    @Published var gpsAuth = ""

    let settings = Settings()
    let ble = BleLink()
    let location = Location()
    private var task: Task<Void, Never>?
    private var uplinkTask: Task<Void, Never>?
    private var uploaderFor: (String, Bool)?
    private var cachedUploader: Uploader?
    private var csv: CsvLog?

    static var docs: URL { FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0] }
    static var plansDir: URL { docs.appendingPathComponent("pollplans") }
    static var sweepDir: URL { docs.appendingPathComponent("sweep") }
    /// An overlay the user imported (OBDb v3 schema), loaded after the bundled one.
    static var userOverlay: URL { docs.appendingPathComponent("overlay.json") }
    static var catalogFile: URL { docs.appendingPathComponent("obdb/catalog.json") }
    static var drivesDir: URL {
        let d = docs.appendingPathComponent("drives")
        try? FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        return d
    }

    init() {
        ble.onLog = { [weak self] s in Task { @MainActor in self?.log(s) } }
        ble.onFound = { [weak self] f in
            Task { @MainActor in
                guard let self else { return }
                if let i = self.found.firstIndex(where: { $0.id == f.id }) { self.found[i] = f } else { self.found.append(f) }
            }
        }
        location.onFix = { [weak self] l in
            Task { @MainActor in
                guard let self, let csv = self.csv else { return }
                let ts = Int64(l.timestamp.timeIntervalSince1970 * 1000)
                csv.row(ts: ts, key: "gps", signal: "GPS_LAT", value: String(format: "%.7f", l.coordinate.latitude), raw: "")
                csv.row(ts: ts, key: "gps", signal: "GPS_LON", value: String(format: "%.7f", l.coordinate.longitude), raw: "")
                csv.row(ts: ts, key: "gps", signal: "GPS_ACC_M", value: String(format: "%.0f", l.horizontalAccuracy), raw: "")
                if l.speed >= 0 { csv.row(ts: ts, key: "gps", signal: "GPS_SPEED_KMH", value: String(format: "%.1f", l.speed * 3.6), raw: "") }
            }
        }
        loadLog()
        let v = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "?"
        log("CarMonitor \(v) started · adapter \(settings.adapterName.isEmpty ? "none" : settings.adapterName) · " +
            "\(settings.vehicleLabel.isEmpty ? "generic OBD-II" : settings.vehicleLabel)" +
            (settings.vin.isEmpty ? "" : " · VIN \(settings.vin)") + " · HA \(settings.webhookUrl.hasPrefix("http") ? "webhook set" : "not set")" +
            " · autostart \(settings.autoStart ? "on" : "off")")
        location.onAuth = { [weak self] st in Task { @MainActor in self?.gpsAuth = Session.describe(st) } }
        gpsAuth = Session.describe(location.status)
        if settings.gps { location.requestPermission() }
        uplinkTask = Task { await uplinkLoop() }
        if !settings.vin.isEmpty { Task { _ = await self.syncWithHa(quiet: true) } }
        if settings.autoStart && settings.adapterId != nil { start() }
    }

    /// The app log, kept on the phone (Documents/app.log, last 2000 lines) so it survives restarts and
    /// background launches, and shown in the Log tab (last 500).
    static var logFile: URL { docs.appendingPathComponent("app.log") }
    private static let logFmt: DateFormatter = { let f = DateFormatter(); f.dateFormat = "dd MMM HH:mm:ss"; return f }()

    func log(_ s: String) {
        let line = Session.logFmt.string(from: Date()) + " " + s
        logLines.append(line)
        if logLines.count > 500 { logLines.removeFirst(logLines.count - 500) }
        if let h = try? FileHandle(forWritingTo: Session.logFile) {
            h.seekToEndOfFile(); h.write(Data((line + "\n").utf8)); try? h.close()
        } else {
            try? Data((line + "\n").utf8).write(to: Session.logFile)
        }
    }

    private func loadLog() {
        guard let text = try? String(contentsOf: Session.logFile, encoding: .utf8) else { return }
        var lines = text.split(separator: "\n").map(String.init)
        if lines.count > 2000 {   // trim the file now and then
            lines = Array(lines.suffix(2000))
            try? Data((lines.joined(separator: "\n") + "\n").utf8).write(to: Session.logFile)
        }
        logLines = Array(lines.suffix(500))
    }

    static func describe(_ st: CLAuthorizationStatus) -> String {
        switch st {
        case .authorizedAlways: return "Allowed always: the route records with the screen off"
        case .authorizedWhenInUse: return "Allowed while using: the route stops when the screen locks. Choose Always in Settings."
        case .denied, .restricted: return "Location is off for CarMonitor: turn it on in Settings to record routes"
        default: return "Not asked yet"
        }
    }

    // MARK: logging

    func start() {
        guard task == nil else { return }
        running = true
        if settings.gps { location.requestPermission() }
        task = Task { await loop() }
    }

    func stop() {
        task?.cancel(); task = nil
        running = false
        ble.disconnect()
        state = "Stopped"
    }

    private func loop() async {
        while !Task.isCancelled {
            guard let id = settings.adapterId else {
                state = "Pick your adapter in Setup"
                try? await Task.sleep(for: .seconds(5)); continue
            }
            state = "Waiting for the car…"
            var drive: CsvLog?
            do {
                try await ble.connect(id)
                state = "Talking to the adapter…"
                let elm = Elm327(transport: ble, log: { s in Task { @MainActor in self.log(s) } })
                try await elm.initialise()
                await readVin(elm)
                // Share sweep hits / plan with HA in the background (no network on the road must not delay logging);
                // what arrives applies from the next connect.
                Task { _ = await self.syncWithHa(quiet: true) }
                let cmds = try loadSignals().forYear(settings.year == 0 ? nil : settings.year)
                let key = settings.vehicleKey
                let logger0 = Logger(elm: elm, commands: cmds, csv: nil, onValue: { _, _, _ in })
                var supported = settings.supported(for: key)
                if supported == nil {
                    state = "Finding what the car supports…"
                    let found = try await logger0.discover()
                    if !found.isEmpty { settings.setSupported(found, for: key) }
                    supported = found
                }
                guard let keys = supported, !keys.isEmpty else {
                    state = "The car isn't answering (ignition off?)"
                    ble.disconnect()
                    try await Task.sleep(for: .seconds(10)); continue
                }
                // Sweep hits imported from the Android app: raw candidates the signalsets don't describe.
                let sweep = settings.vin.isEmpty || !settings.logSweepHits ? [] : SweepHits.commands(SweepHits.load(dir: Session.sweepDir, vin: settings.vin)?.keys ?? [],
                                                                           except: Set(cmds.map { $0.key }))
                let used = cmds.filter { keys.contains($0.key) } + sweep
                if !sweep.isEmpty { log("polling \(sweep.count) sweep hits as raw candidates") }
                // An adapter powered from the OBD port stays up with the engine off: only start a drive (CSV, GPS)
                // when the car actually answers.
                if let c = used.first(where: { $0.service == "01" }) ?? used.first,
                   case .positive = try await elm.request(c.request, hdr: c.hdr, rax: .some(c.rax)) {} else {
                    state = "Car is off: waiting"
                    ble.disconnect()
                    try await Task.sleep(for: .seconds(30)); continue
                }
                let names = Dictionary(used.flatMap { c in c.signals.map { ($0.id, ($0.name, HaDefs.haUnit($0.fmt.unit) ?? "")) } }, uniquingKeysWith: { a, _ in a })
                let d = try CsvLog(dir: Session.drivesDir)
                drive = d; csv = d
                let keyOf = Dictionary(used.flatMap { c in c.signals.map { ($0.id, c.key) } }, uniquingKeysWith: { a, _ in a })
                let plan = settings.vin.isEmpty ? [:] : (PollPlan.load(dir: Session.plansDir, vin: settings.vin)?.tiers ?? [:])
                let logger = Logger(elm: elm, commands: used, csv: d, log: { s in Task { @MainActor in self.log(s) } }, plan: plan,
                                    slots: settings.pollMode == "slots" ? .init(fast: settings.fastSlots, medium: settings.mediumSlots) : nil) { id, v, ts in
                    let text: String, num: Double?
                    switch v { case .num(let x): text = Logger.fmtNum(x); num = x; case .text(let s): text = s; num = nil }
                    let at = Date(timeIntervalSince1970: Double(ts) / 1000)
                    Task { @MainActor in
                        let n = names[id] ?? (id, "")
                        self.live[id] = Live(id: id, name: n.0, value: text, unit: n.1, key: keyOf[id] ?? "", number: num, at: at)
                        if Session.speedIds.contains(id), let kmh = num { self.addSpeed(kmh, at) }
                    }
                }
                await logger.use(supported: keys + sweep.map { $0.key })
                let t = await logger.tierCounts()
                tiers = "\(t.fast) fast · \(t.medium) medium · \(t.slow) slow" + (plan.isEmpty ? "" : " (poll plan)")
                    + (settings.pollMode == "slots" ? " · slots \(settings.fastSlots)/\(settings.mediumSlots)/\(6 - settings.fastSlots - settings.mediumSlots)" : "")
                tierOf = Dictionary(used.map { ($0.key, Logger.tier($0, plan: plan)) }, uniquingKeysWith: { a, _ in a })
                trip = Trip(started: Date())
                if let up = uploader() {
                    await up.setDefs(HaDefs.defs(for: used.filter { settings.candidates || $0.validated }, plan: plan))
                    await up.setStatus("online")
                }
                validatedIds = Set(used.filter { $0.validated }.flatMap { $0.signals.map { $0.id } })
                let f = FuelTracker(fuel: .petrol, tankLitres: settings.tankLitres > 0 ? settings.tankLitres : nil,
                                    assumedLambda: settings.assumedLambda > 0 ? settings.assumedLambda : nil)
                f.restore(settings.fuelState)
                f.startTrip()
                fuel = f; dash = Dash()
                if settings.gps { location.start() }
                state = "Logging"
                log("logging \(used.count) commands to \(d.url.lastPathComponent)")
                let ticker = Task { @MainActor in
                    var n = 0
                    while !Task.isCancelled {
                        self.fuelTick(); n += 1
                        if n % 60 == 0 { self.settings.fuelState = f.state() }
                        try? await Task.sleep(for: .seconds(1))
                    }
                }
                defer { ticker.cancel() }
                try await logger.run(stop: { Task.isCancelled })
            } catch {
                if !Task.isCancelled { log("stopped: \(error.localizedDescription)") }
            }
            location.stop()
            if let f = fuel { f.endTrip(); settings.fuelState = f.state(); fuel = nil }
            csv = nil
            drive?.close()
            if let d = drive, (try? FileManager.default.attributesOfItem(atPath: d.url.path)[.size] as? Int) ?? 0 <= 30 {
                try? FileManager.default.removeItem(at: d.url)   // header only: nothing was logged
            }
            if let up = uploader() { await up.setStatus("offline") }
            live = [:]
            ble.disconnect()
            if !Task.isCancelled { try? await Task.sleep(for: .seconds(3)) }
        }
    }

    static func bundled(_ dir: String, _ name: String) -> Data? {
        Bundle.main.url(forResource: name, withExtension: "json", subdirectory: dir).flatMap { try? Data(contentsOf: $0) }
    }

    /// Same layers as the Android app (Prefs.library): SAE J1979 + generic fixes (bundled), the make's shared file,
    /// the model's file (downloaded, or bundled for the CX-5), then the model's overlay (bundled), later winning.
    /// The overlay is where the CX-5's diesel DIDs live, so poll plans for them only match with it loaded.
    func loadSignals() throws -> SignalSet {
        var sets: [SignalSet] = []
        if let d = Session.bundled("obdb", "SAEJ1979") { sets.append(try SignalSet.parse(name: "SAEJ1979", json: d)) }
        if let d = Session.bundled("overlay", "_fixes") { sets.append(try SignalSet.parse(name: "fixes", json: d)) }
        let repo = settings.vehicleRepo
        if !repo.isEmpty {
            if let v = Catalog.parseRepoName(repo), !v.isMakeFallback {
                let make = v.make.replacingOccurrences(of: " ", with: "-")
                if let d = try? Data(contentsOf: Session.docs.appendingPathComponent("obdb/" + make + "-make.json")) {
                    sets.append(try SignalSet.parse(name: make, json: d))
                }
            }
            let file = Session.docs.appendingPathComponent("obdb/" + repo + "-" + settings.vehicleFile)
            if let d = (try? Data(contentsOf: file)) ?? Session.bundled("obdb", repo) { sets.append(try SignalSet.parse(name: repo, json: d)) }
            if let d = Session.bundled("overlay", repo) { sets.append(try SignalSet.parse(name: "overlay", json: d)) }
        }
        if let d = try? Data(contentsOf: Session.userOverlay) { sets.append(try SignalSet.parse(name: "user overlay", json: d)) }
        return SignalSet.merge(name: repo.isEmpty ? "generic" : repo, sets)
    }

    // MARK: Home Assistant

    func uploader(past: Bool? = nil) -> Uploader? {
        let u = settings.webhookUrl
        guard u.hasPrefix("http"), let url = URL(string: u) else { return nil }
        let p = past ?? settings.uploadPast
        if past == nil, let f = uploaderFor, f.0 == u, f.1 == p, let up = cachedUploader { return up }
        let up = Uploader(url: url, dir: Session.drivesDir, uploadPast: p, log: { s in Task { @MainActor in self.log(s) } })
        if past == nil { uploaderFor = (u, p); cachedUploader = up }
        return up
    }

    /// Every 3 s: send new rows; while idle, an empty post every 30 s keeps Connected honest.
    private func uplinkLoop() async {
        var tick = 0
        while !Task.isCancelled {
            if let up = uploader() {
                if running || tick % 10 == 0 { await up.flush() }
                if !running && tick % 10 == 0 { await up.probe() }
                connected = await up.connected
                unsent = await up.pending().count
            } else { connected = false }
            tick += 1
            try? await Task.sleep(for: .seconds(3))
        }
    }

    func uploadDrives() async {
        guard let up = uploader(past: true) else { log("Set the webhook URL first"); return }
        let todo = await up.pending().count
        if todo == 0 { log("Every drive is already in Home Assistant"); return }
        var rows = 0
        for _ in 0..<50 { let n = await up.flush(); rows += n; if n == 0 { break } }
        let left = await up.pending().count
        log(left == 0 ? "Uploaded \(todo) drives (\(rows) readings)" : "Uploaded \(rows) readings; \(left) drives left: \(await up.lastError ?? "will retry")")
        unsent = await uploader()?.pending().count ?? 0
    }

    func testWebhook() async -> String {
        guard let url = URL(string: settings.webhookUrl), settings.webhookUrl.hasPrefix("http") else { return "Paste the webhook URL first" }
        do {
            let (code, _) = try await Uploader.httpPost(url, Data(#"{"drive":"test","rows":[]}"#.utf8))
            if (200..<300).contains(code) { connected = true; return "The integration answered." }
            return code == 404 ? "Webhook not found (404): check the URL" : "Integration test failed: HTTP \(code)"
        } catch {
            return "Can't reach Home Assistant: \(error.localizedDescription)"
        }
    }

    // MARK: vehicle

    /// The whole OBDb catalogue, cached on the phone: GitHub allows 60 unauthenticated requests an hour and a
    /// refresh is ~8 pages. A page with fewer than 100 entries is the last (counted before filtering, so archived
    /// and template repos can't end the walk early).
    func catalogue(refresh: Bool = false) async throws -> [VehicleRef] {
        if !refresh {
            // The phone's own refresh if there is one, else the snapshot shipped with the app: no network needed.
            for data in [try? Data(contentsOf: Session.catalogFile), Bundle.main.url(forResource: "obdb-catalog", withExtension: "json").flatMap { try? Data(contentsOf: $0) }] {
                if let data, let names = try? JSONDecoder().decode([String].self, from: data), !names.isEmpty {
                    return names.compactMap(Catalog.parseRepoName)
                }
            }
        }
        var all: [VehicleRef] = []
        for page in 1...20 {
            var req = URLRequest(url: Catalog.reposPageURL(page))
            req.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
            let (data, resp) = try await URLSession.shared.data(for: req)
            let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
            if code == 403 || code == 429 {
                throw LookupError("GitHub's limit for this network is used up (60 requests an hour, often shared on mobile data). The list built into the app still works: search without refreshing.")
            }
            if code != 200 { throw LookupError("GitHub answered HTTP \(code)") }
            all += Catalog.parseReposPage(data)
            if Catalog.rawCount(data) < 100 { break }
        }
        if all.isEmpty { throw LookupError("the OBDb catalogue came back empty") }
        try FileManager.default.createDirectory(at: Session.catalogFile.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONEncoder().encode(all.map { $0.repo }).write(to: Session.catalogFile)
        log("OBDb catalogue: \(all.count) vehicles")
        return all
    }

    func searchVehicles(_ q: String, refresh: Bool = false) async throws -> [VehicleRef] {
        let all = try await catalogue(refresh: refresh)
        let found = Catalog.search(all, query: q)
        // Nothing for "Mazda CX-5 2.2"? Fall back to the make's own repo so the user still gets its signals.
        if found.isEmpty, let make = q.split(separator: " ").first.map(String.init) {
            return Catalog.search(all, query: make)
        }
        return found
    }

    /// What the search box starts with: the make from the VIN, else the chosen vehicle's make.
    var suggestedQuery: String {
        Catalog.makeFromVin(settings.vin) ?? Catalog.parseRepoName(settings.vehicleRepo)?.make ?? ""
    }

    func genericVehicle() {
        settings.vehicleRepo = ""; settings.vehicleFile = ""; settings.vehicleLabel = ""
        log("vehicle: generic OBD-II")
        objectWillChange.send()
    }

    /// Connect, read the VIN and disconnect, without logging: for finding the car in Setup.
    func identify() async -> String {
        guard !running else { return settings.vin.isEmpty ? "Stop logging first" : "VIN \(settings.vin)" }
        guard let id = settings.adapterId else { return "Pick your adapter first" }
        busy = "Reading the VIN…"
        defer { busy = ""; ble.disconnect() }
        do {
            try await withThrowingTaskGroup(of: Void.self) { g in
                g.addTask { try await self.ble.connect(id) }
                g.addTask { try await Task.sleep(for: .seconds(20)); throw LookupError("adapter not found: is the car on?") }
                try await g.next(); g.cancelAll()
            }
            let elm = Elm327(transport: ble, log: { s in Task { @MainActor in self.log(s) } })
            try await elm.initialise()
            await readVin(elm)
        } catch { return error.localizedDescription }
        if settings.vin.isEmpty { return "The car didn't report a VIN (ignition on?)" }
        let make = Catalog.makeFromVin(settings.vin)
        return "VIN \(settings.vin)" + (make.map { " · \($0)" } ?? "") + (settings.year > 0 ? " · \(settings.year)" : "")
    }

    private func readVin(_ elm: Elm327) async {
        guard case let .positive(data, _, _) = try? await elm.request("0902"), let vin = Vin.parse(data) else { return }
        if vin != settings.vin { log("VIN \(vin)") }
        settings.vin = vin
        if settings.year == 0, let y = Catalog.yearFromVin(vin) { settings.year = y; log("model year \(y) from the VIN") }
        objectWillChange.send()
    }

    // MARK: dashboard

    static let speedIds: Set<String> = ["VSS", "CX5_VSS"]
    /// First present number among ids (OBDb names differ per car: VSS vs CX5_VSS).
    func number(_ ids: String...) -> Double? { ids.lazy.compactMap { self.live[$0]?.number }.first }

    /// Once a second while logging: fuel level, rate, economy and range, and whether the DPF is regenerating.
    private func fuelTick() {
        guard let f = fuel else { return }
        if let t = live["FUEL_TYP"]?.value, let type = FuelType.fromJ1979(t) { f.fuel = type }
        let v: (String) -> Double? = { id in self.validatedIds.contains(id) ? self.live[id]?.number : nil }
        f.observeLevel(v)
        f.update(Int64(Date().timeIntervalSince1970 * 1000), v, speedKmh: v("VSS") ?? v("CX5_VSS"))
        // Regen: the J1979 status if the ECU has it, else post-DPF exhaust above 450 °C (Android's rule).
        let regen = v("PF_REGEN_STAT").map { $0 >= 1 }
            ?? ["MZD_EGT_POST_DPF", "DPF1_OUTT", "CX5_EXH_GAS_T_2"].lazy.compactMap(v).first.map { $0 >= 450 }
            ?? dash.regen
        dash = Dash(remainingL: f.remainingLitres(v), rangeKm: f.rangeKm(v), tripLPer100: f.tripLPer100,
                    avgLPer100: f.fillToFillLPer100 ?? f.longRunLPer100, regen: regen)
    }

    // MARK: export and overlay

    /// The newest drive CSV on the phone.
    var lastDrive: URL? {
        (try? FileManager.default.contentsOfDirectory(at: Session.drivesDir, includingPropertiesForKeys: nil))?
            .filter { $0.lastPathComponent.hasPrefix("drive-") && $0.pathExtension == "csv" }
            .max { $0.lastPathComponent < $1.lastPathComponent }
    }

    /// A GPX track from the last drive's GPS rows, written to a temporary file; nil without GPS.
    func lastTrack() -> URL? {
        guard let f = lastDrive, let text = try? String(contentsOf: f, encoding: .utf8) else { return nil }
        var lat: [Int64: String] = [:], pts: [(Int64, String, String)] = []
        for line in text.split(separator: "\n") {
            let p = line.split(separator: ",", omittingEmptySubsequences: false).map(String.init)
            guard p.count >= 4, let ts = Int64(p[0]) else { continue }
            if p[2] == "GPS_LAT" { lat[ts] = p[3] } else if p[2] == "GPS_LON", let la = lat[ts] { pts.append((ts, la, p[3])) }
        }
        if pts.isEmpty { return nil }
        let iso = ISO8601DateFormatter()
        let seg = pts.map { "<trkpt lat=\"\($0.1)\" lon=\"\($0.2)\"><time>\(iso.string(from: Date(timeIntervalSince1970: Double($0.0) / 1000)))</time></trkpt>" }
        let gpx = "<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n<gpx version=\"1.1\" creator=\"CarMonitor\" xmlns=\"http://www.topografix.com/GPX/1/1\"><trk><name>"
            + f.deletingPathExtension().lastPathComponent + "</name><trkseg>\n" + seg.joined(separator: "\n") + "\n</trkseg></trk></gpx>\n"
        let out = FileManager.default.temporaryDirectory.appendingPathComponent(f.deletingPathExtension().lastPathComponent + ".gpx")
        return (try? Data(gpx.utf8).write(to: out)) != nil ? out : nil
    }

    /// Import an overlay JSON (OBDb v3 schema, as on Android); discovery runs again so its commands are tried.
    func importOverlay(_ url: URL) -> String {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        do {
            let d = try Data(contentsOf: url)
            let set = try SignalSet.parse(name: "user overlay", json: d)
            try d.write(to: Session.userOverlay)
            settings.setSupported(nil, for: settings.vehicleKey)
            return "Overlay imported: \(set.commands.count) commands. Discovery runs on the next connect."
        } catch { return "Not an overlay: \(error.localizedDescription)" }
    }

    func removeOverlay() -> String {
        try? FileManager.default.removeItem(at: Session.userOverlay)
        settings.setSupported(nil, for: settings.vehicleKey)
        return "Imported overlay removed"
    }

    var hasUserOverlay: Bool { FileManager.default.fileExists(atPath: Session.userOverlay.path) }

    private func addSpeed(_ kmh: Double, _ at: Date) {
        if let (v, t) = trip.lastSpeed {
            let dt = at.timeIntervalSince(t)
            if dt > 0 && dt < 30 { trip.km += (v + kmh) / 2 * dt / 3600 }   // a long gap is a dropout: don't guess
        }
        trip.lastSpeed = (kmh, at)
    }

    // MARK: poll plan

    var plan: PollPlan? { settings.vin.isEmpty ? nil : PollPlan.load(dir: Session.plansDir, vin: settings.vin) }

    var planNote: String {
        if settings.vin.isEmpty { return "No VIN yet: connect to the car (or Read VIN) first" }
        guard let p = plan else { return "No poll plan for \(settings.vin)" }
        return "\(p.tiers.count) overrides for \(p.vin)"
    }

    func importPlan(_ url: URL) -> String {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        do {
            let p = try PollPlan.fromJson(try Data(contentsOf: url))
            try p.save(dir: Session.plansDir)
            log("poll plan imported for \(p.vin): \(p.tiers.count) overrides")
            objectWillChange.send()
            let other = !settings.vin.isEmpty && p.vin != settings.vin
            return "Poll plan saved for \(p.vin): \(p.tiers.count) overrides" +
                (other ? " (not the current car: used when that VIN connects)" : running ? ". Applies from the next connect." : ".")
        } catch {
            return "Couldn't import: \(error.localizedDescription)"
        }
    }

    /// Put one command on a tier in this car's poll plan (creating the plan), from the Live tab.
    /// nil removes the override. Applies from the next connect, like an imported plan.
    func setTier(_ key: String, _ tier: Int?) -> String {
        guard !settings.vin.isEmpty else { return "No VIN yet: the plan is kept per car" }
        var tiers = plan?.tiers ?? [:]
        tiers[key] = tier
        do {
            try PollPlan(vin: settings.vin, tiers: tiers).save(dir: Session.plansDir)
            objectWillChange.send()
            return "\(key) → \(tier.flatMap { PollPlan.names[$0] } ?? "default"). Applies from the next connect."
        } catch { return error.localizedDescription }
    }

    var sweepCount: Int { settings.vin.isEmpty ? 0 : SweepHits.load(dir: Session.sweepDir, vin: settings.vin)?.keys.count ?? 0 }

    /// Import an Android profile export (or per-VIN sweep file): its sweep hits are polled from the next connect,
    /// and its VIN and discovery results are used if the phone has none yet.
    func importProfile(_ url: URL) -> String {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        do {
            let data = try Data(contentsOf: url)
            let h = try SweepHits.fromJson(data)
            if !settings.vin.isEmpty && settings.vin != h.vin {
                return "That profile is for \(h.vin), but this car is \(settings.vin): not imported"
            }
            if settings.vin.isEmpty { settings.vin = h.vin }
            if settings.year == 0, let y = h.modelYear { settings.year = y }
            let all = try h.merged(into: Session.sweepDir)
            log("profile imported for \(h.vin): \(h.keys.count) sweep hits (\(all.keys.count) kept)")
            // The profile names its car (newer exports): switch to it. An older one doesn't: point at the VIN's make.
            var car = ""
            let repo = ((try? JSONSerialization.jsonObject(with: data)) as? [String: Any])?["vehicleRepo"] as? String ?? ""
            if !repo.isEmpty, repo != settings.vehicleRepo, let v = Catalog.parseRepoName(repo) {
                car = " Switching the car to \(v.label)."
                Task {
                    do { try await chooseVehicle(v); log("vehicle from the profile: \(v.label)") }
                    catch { log("couldn't switch to \(v.label): \(error.localizedDescription)") }
                }
            } else if repo.isEmpty && settings.vehicleRepo.isEmpty {
                car = " This profile doesn't say which car it is: pick yours under Find your car in OBDb"
                    + (Catalog.makeFromVin(h.vin).map { " (\($0), from the VIN)." } ?? ".")
            }
            objectWillChange.send()
            return "\(all.keys.count) sweep hits for \(h.vin): polled as raw candidates from the next connect." + car
        } catch {
            return "Couldn't import: \(error.localizedDescription)"
        }
    }

    /// Merge this car's sweep hits and poll plan with Home Assistant's (CarMonitor integration, same webhook).
    /// The phone's plan, if it has one, replaces HA's; without one it takes HA's. Sweep hits only grow.
    func syncWithHa(quiet: Bool = false) async -> String {
        guard !settings.vin.isEmpty else { return "No VIN yet: Read VIN first" }
        guard settings.webhookUrl.hasPrefix("http"), let url = URL(string: settings.webhookUrl) else { return "Set the Home Assistant webhook first" }
        let vin = settings.vin
        let local = SweepHits.load(dir: Session.sweepDir, vin: vin)?.keys ?? []
        do {
            let (code, data) = try await Uploader.httpPost(url, CarSync.request(vin: vin, sweep: local, plan: plan))
            guard (200..<300).contains(code) || code == 400 else { throw LookupError("Home Assistant answered HTTP \(code)") }
            let r = try CarSync.parse(data, vin: vin)
            let all = try r.sweep.merged(into: Session.sweepDir)
            let hadPlan = plan != nil
            if !hadPlan, let p = r.plan { try p.save(dir: Session.plansDir) }
            objectWillChange.send()
            let msg = "Synced with Home Assistant: \(all.keys.count) sweep hits" +
                (r.plan == nil ? ", no poll plan" : hadPlan ? ", poll plan sent" : ", poll plan received (\(r.plan!.tiers.count) overrides)")
            log(msg)
            return msg
        } catch {
            let msg = "Sync with Home Assistant failed: \(error.localizedDescription)"
            log(msg)
            return msg
        }
    }

    func removePlan() {
        guard !settings.vin.isEmpty else { return }
        try? FileManager.default.removeItem(at: Session.plansDir.appendingPathComponent(PollPlan.fileName(vin: settings.vin)))
        objectWillChange.send()
    }

    /// The current car's plan file, to share; nil without one.
    var planFile: URL? {
        guard plan != nil else { return nil }
        return Session.plansDir.appendingPathComponent(PollPlan.fileName(vin: settings.vin))
    }

    struct LookupError: LocalizedError { let message: String; init(_ m: String) { message = m }; var errorDescription: String? { message } }

    private static func get(_ url: URL) async throws -> Data {
        let (data, resp) = try await URLSession.shared.data(from: url)
        let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
        guard code == 200 else { throw LookupError(code == 403 || code == 429 ? "GitHub limit reached for this network" : "HTTP \(code) for \(url.lastPathComponent)") }
        return data
    }

    /// Download the model's signalset (year file if there is one) and the make's shared file. The year listing uses
    /// the rate-limited GitHub API, so when it fails we take default.json from raw.githubusercontent.com (not
    /// limited); with no network at all, a bundled file (the CX-5) still works.
    func chooseVehicle(_ v: VehicleRef) async throws {
        let year = settings.year == 0 ? nil : settings.year
        var file = "default.json"
        if let listing = try? await Session.get(Catalog.dirURL(repo: v.repo)) { file = Catalog.chooseFile(Catalog.parseDirListing(listing), year: year) }
        let dir = Session.docs.appendingPathComponent("obdb")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        do {
            let data = try await Session.get(Catalog.rawURL(repo: v.repo, file: file))
            _ = try SignalSet.parse(name: v.repo, json: data)   // refuse a broken file before saving it
            try data.write(to: dir.appendingPathComponent(v.repo + "-" + file))
        } catch {
            guard Session.bundled("obdb", v.repo) != nil else { throw error }
            log("download failed (\(error.localizedDescription)): using the bundled \(v.repo) file")
        }
        if !v.isMakeFallback {
            let make = v.make.replacingOccurrences(of: " ", with: "-")
            if let d = try? await Session.get(Catalog.rawURL(repo: make, file: "default.json")), (try? SignalSet.parse(name: make, json: d)) != nil {
                try? d.write(to: dir.appendingPathComponent(make + "-make.json"))
            }
        }
        settings.vehicleRepo = v.repo; settings.vehicleFile = file; settings.vehicleLabel = v.label
        log("vehicle: \(v.label) (\(file))")
        objectWillChange.send()
    }
}
