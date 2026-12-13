import SwiftUI
import UniformTypeIdentifiers
import CoreLocation
import CarMonitorKit

struct RootView: View {
    @EnvironmentObject var s: Session
    var body: some View {
        TabView {
            DriveView().tabItem { Label("Drive", systemImage: "gauge.with.dots.needle.67percent") }
            LiveView().tabItem { Label("Live data", systemImage: "waveform.path.ecg") }
            CarView().tabItem { Label("Car", systemImage: "car") }
            HomeAssistantView().tabItem { Label("Home Assistant", systemImage: "house") }
            LogView().tabItem { Label("Log", systemImage: "list.bullet.rectangle") }
        }
        .preferredColorScheme(s.settings.theme == "dark" ? .dark : s.settings.theme == "light" ? .light : nil)
    }
}

// MARK: Drive: the dashboard

struct DriveView: View {
    @EnvironmentObject var s: Session
    private let cols = [GridItem(.flexible(), spacing: 12), GridItem(.flexible(), spacing: 12)]

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    HStack {
                        StatusChip(text: s.state, on: s.state == "Logging")
                        Spacer()
                        Text(s.connected ? "HA connected" : "HA offline").font(.subheadline).foregroundStyle(.secondary)
                    }
                    if s.settings.layout == "compact" {
                        HStack { ForEach(readings.prefix(2), id: \.0) { r in Tile(label: r.0, value: r.1, unit: r.2) } }
                        VStack(spacing: 10) {
                            ForEach(readings.dropFirst(2), id: \.0) { r in ListRow(label: r.0, value: (r.1 + " " + r.2).trimmingCharacters(in: .whitespaces)) }
                            ListRow(label: "Fuel", value: fuelText)
                            if let p = fuelPct { ProgressView(value: min(max(p / 100, 0), 1)) }
                            ListRow(label: "Range", value: rangeText ?? "learning…")
                            ListRow(label: "Economy", value: economyText ?? "learning…")
                            ListRow(label: "DPF", value: dpfText)
                            ListRow(label: "Trip", value: tripText)
                        }
                        .padding().background(Color(.secondarySystemBackground), in: RoundedRectangle(cornerRadius: 20))
                    } else {
                        LazyVGrid(columns: cols, spacing: 12) {
                            ForEach(readings, id: \.0) { r in Tile(label: r.0, value: r.1, unit: r.2) }
                        }
                        Card(title: "Fuel") {
                            Text(fuelText).font(.title3.weight(.semibold))
                            if let p = fuelPct { ProgressView(value: min(max(p / 100, 0), 1)) }
                            Text("Range " + (rangeText ?? "—") + " · economy " + (economyText ?? "learning"))
                                .font(.subheadline).foregroundStyle(.secondary)
                        }
                        Card(title: "DPF") { Text(dpfText).font(.title3.weight(.semibold)) }
                        Card(title: "This trip") { Text(tripText).font(.title3.weight(.semibold)) }
                    }
                    Button(s.running ? "Stop logging" : "Start logging") { s.running ? s.stop() : s.start() }
                        .buttonStyle(.borderedProminent).controlSize(.large).frame(maxWidth: .infinity)
                    Text("Don't use or adjust the app while driving: set it up parked and let it run.")
                        .font(.footnote).foregroundStyle(.secondary)
                }
                .padding()
            }
            .navigationTitle(s.settings.vehicleLabel.isEmpty ? "Generic OBD-II" : s.settings.vehicleLabel)
            .navigationBarTitleDisplayMode(.inline)
        }
    }

    private var u: Units { s.settings.units }
    private func fmt(_ v: Double?, _ dp: Int = 0) -> String { v.map { String(format: "%.\(dp)f", $0) } ?? "—" }
    /// Speed, RPM, coolant and exhaust: (label, value, unit), in the display units.
    private var readings: [(String, String, String)] {
        [("Speed", fmt(s.number("VSS", "CX5_VSS").map(u.speed)), u.speedUnit),
         ("RPM", fmt(s.number("RPM", "CX5_RPM")), ""),
         ("Coolant", fmt(s.number("ECT", "CX5_ECT").map(u.temp)), u.tempUnit),
         ("Exhaust", fmt(s.number("CX5_EXH_GAS_T_1", "MZD_EGT_POST_DPF", "DPF1_OUTT", "EGT11").map(u.temp)), u.tempUnit)]
    }
    private var fuelPct: Double? { s.number("FLI", "CX5_FLI") }
    private var fuelText: String {
        if let rem = s.dash.remainingL { return String(format: "%.1f %@", u.volume(rem), u.volumeUnit) + (fuelPct.map { String(format: " · %.0f%%", $0) } ?? "") }
        if let p = fuelPct { return String(format: "%.0f%% (set the tank size in Car for litres)", p) }
        return "—"
    }
    private var rangeText: String? { s.dash.rangeKm.map { fmt(u.distance($0)) + " " + u.distanceUnit } }
    private var economyText: String? { (s.dash.tripLPer100 ?? s.dash.avgLPer100).map { fmt(u.economy($0), 1) + " " + u.economyUnit } }
    private var dpfText: String {
        guard s.running else { return "—" }
        let since = s.number("MAZDA_DPF_REGEN_DIST").map { fmt(u.distance($0)) + " " + u.distanceUnit + " since regen" }
        return ([s.dash.regen ? "Regenerating" : "No regen"] + [since].compactMap { $0 }).joined(separator: " · ")
    }
    private var tripText: String {
        guard s.running, let start = s.trip.started, s.state == "Logging" else { return "No trip" }
        let mins = Int(Date().timeIntervalSince(start) / 60)
        return fmt(u.distance(s.trip.km), 1) + " " + u.distanceUnit + " · \(mins) min"
    }
}

struct ListRow: View {
    let label: String, value: String
    var body: some View {
        HStack { Text(label); Spacer(); Text(value).fontWeight(.semibold).monospacedDigit() }
    }
}

struct StatusChip: View {
    let text: String, on: Bool
    var body: some View {
        HStack(spacing: 8) {
            Circle().fill(on ? Color.green : Color.gray).frame(width: 8, height: 8)
            Text(text).font(.subheadline.weight(.medium)).lineLimit(1)
        }
        .padding(.horizontal, 12).padding(.vertical, 6)
        .background(on ? Color.green.opacity(0.18) : Color.gray.opacity(0.15), in: RoundedRectangle(cornerRadius: 8))
    }
}

struct Tile: View {
    let label: String, value: String, unit: String
    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(label.uppercased()).font(.caption.weight(.semibold)).foregroundStyle(.secondary)
            HStack(alignment: .firstTextBaseline, spacing: 4) {
                Text(value).font(.system(size: 36, weight: .medium, design: .rounded)).monospacedDigit()
                    .lineLimit(1).minimumScaleFactor(0.5)
                if !unit.isEmpty { Text(unit).font(.body).foregroundStyle(.secondary) }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading).padding()
        .background(Color(.secondarySystemBackground), in: RoundedRectangle(cornerRadius: 20))
    }
}

struct Card<Content: View>: View {
    let title: String
    @ViewBuilder var content: Content
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title.uppercased()).font(.caption.weight(.semibold)).foregroundStyle(.tint)
            content
        }
        .frame(maxWidth: .infinity, alignment: .leading).padding()
        .background(Color(.secondarySystemBackground), in: RoundedRectangle(cornerRadius: 20))
    }
}

// MARK: Live data: every signal the logger is reading

struct LiveView: View {
    @EnvironmentObject var s: Session
    @State private var filter = ""
    @State private var byCommand = false
    @State private var note = ""

    var body: some View {
        NavigationStack {
            TimelineView(.periodic(from: .now, by: 1)) { ctx in
                List {
                    if !note.isEmpty { Section { Text(note).font(.footnote) } }
                    if s.live.isEmpty {
                        Section {
                            Text(s.running ? "Waiting for the first readings…" : "Start logging to see live data.")
                                .foregroundStyle(.secondary)
                        }
                    } else if byCommand {
                        ForEach(groups, id: \.0) { key, rows in
                            Section(key) { ForEach(rows) { row($0, now: ctx.date) } }
                        }
                    } else {
                        Section {
                            ForEach(rows) { row($0, now: ctx.date) }
                        } header: {
                            Text(s.tiers.isEmpty ? "\(rows.count) signals" : "\(rows.count) signals · \(s.tiers)")
                        } footer: {
                            Text("Touch and hold a signal to poll its command fast, medium or slow.")
                        }
                    }
                }
            }
            .searchable(text: $filter, prompt: "Signal, ID or command")
            .navigationTitle("Live data")
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Picker("Group", selection: $byCommand) {
                        Text("A–Z").tag(false); Text("By command").tag(true)
                    }.pickerStyle(.segmented).fixedSize()
                }
            }
        }
    }

    private var rows: [Session.Live] {
        let q = filter.lowercased()
        return s.live.values
            .filter { q.isEmpty || $0.name.lowercased().contains(q) || $0.id.lowercased().contains(q) || $0.key.lowercased().contains(q) }
            .sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }
    private var groups: [(String, [Session.Live])] {
        Dictionary(grouping: rows, by: { $0.key.isEmpty ? "Other" : $0.key }).sorted { $0.key < $1.key }
    }

    private func tierName(_ key: String) -> String {
        let override = s.plan?.tiers[key]
        let t = override ?? s.tierOf[key]
        return (t.flatMap { PollPlan.names[$0] } ?? "") + (override != nil ? " (plan)" : "")
    }

    private func row(_ v: Session.Live, now: Date) -> some View {
        let age = now.timeIntervalSince(v.at)
        return HStack(alignment: .firstTextBaseline) {
            VStack(alignment: .leading, spacing: 2) {
                Text(v.name)
                Text(v.id + (v.key.isEmpty ? "" : " · " + v.key) + (tierName(v.key).isEmpty ? "" : " · " + tierName(v.key)))
                    .font(.caption2.monospaced()).foregroundStyle(.secondary)
            }
            Spacer()
            VStack(alignment: .trailing, spacing: 2) {
                Text(v.text).font(.body.weight(.semibold)).monospacedDigit()
                Text(age < 2 ? "now" : age < 90 ? "\(Int(age)) s ago" : "\(Int(age / 60)) min ago")
                    .font(.caption2).foregroundStyle(age > 30 ? .orange : .secondary)
            }
        }
        .contextMenu {
            if !v.key.isEmpty {
                Section(v.key) {
                    Button("Poll fast") { note = s.setTier(v.key, 2) }
                    Button("Poll medium") { note = s.setTier(v.key, 1) }
                    Button("Poll slow") { note = s.setTier(v.key, 0) }
                    if s.plan?.tiers[v.key] != nil { Button("Default tier", role: .destructive) { note = s.setTier(v.key, nil) } }
                }
            }
        }
    }
}

// MARK: Car: vehicle lookup, adapter, poll plan

struct CarView: View {
    @EnvironmentObject var s: Session
    @State private var scanning = false
    @State private var query = ""
    @State private var results: [VehicleRef] = []
    @State private var searching = false
    @State private var message = ""
    @State private var year = 0
    @State private var tank = ""
    @State private var auto = false
    @State private var importing = false
    @State private var importKind = "plan"
    @State private var mode = "auto"
    @State private var fast = 3
    @State private var medium = 2
    @State private var lambda = ""
    @State private var logSweep = true
    @State private var candidates = true

    var body: some View {
        NavigationStack {
            Form {
                Section("Vehicle") {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(s.settings.vehicleLabel.isEmpty ? "Generic OBD-II" : s.settings.vehicleLabel).font(.headline)
                        Text(s.settings.vehicleRepo.isEmpty ? "SAE J1979 only" : s.settings.vehicleFile)
                            .font(.caption).foregroundStyle(.secondary)
                        if !s.settings.vin.isEmpty {
                            Text("VIN " + s.settings.vin).font(.caption.monospaced()).foregroundStyle(.secondary).textSelection(.enabled)
                        }
                    }
                    Button(s.busy.isEmpty ? "Read VIN from the car" : s.busy) {
                        Task {
                            message = await s.identify()
                            year = s.settings.year
                            if query.isEmpty { query = s.suggestedQuery }
                        }
                    }.disabled(!s.busy.isEmpty || s.running)
                    Picker("Model year", selection: $year) {
                        Text("Not set").tag(0)
                        ForEach((1996...2030).reversed(), id: \.self) { Text(String($0)).tag($0) }
                    }.onChange(of: year) { _, v in s.settings.year = v }
                    TextField("Fuel tank (litres)", text: $tank).keyboardType(.decimalPad)
                        .onChange(of: tank) { _, v in s.settings.tankLitres = Double(v.replacingOccurrences(of: ",", with: ".")) ?? 0 }
                    VStack(alignment: .leading, spacing: 2) {
                        TextField("Assumed lambda (diesel)", text: $lambda).keyboardType(.decimalPad)
                            .onChange(of: lambda) { _, v in s.settings.assumedLambda = Double(v.replacingOccurrences(of: ",", with: ".")) ?? 0 }
                        Text("Diesel fuel estimate from airflow when the car reports no lambda: about 1.8 in town. 0 turns it off.")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
                Section {
                    HStack {
                        TextField("Make or model, e.g. Mazda CX-5", text: $query).autocorrectionDisabled()
                            .textInputAutocapitalization(.never).onSubmit { search(refresh: false) }
                        if searching { ProgressView() } else { Button("Search") { search(refresh: false) } }
                    }
                    ForEach(results.prefix(30), id: \.self) { v in
                        Button {
                            Task {
                                do { try await s.chooseVehicle(v); results = []; message = "Vehicle set: \(v.label)" }
                                catch { message = error.localizedDescription }
                            }
                        } label: {
                            HStack {
                                Text(v.label)
                                Spacer()
                                if v.repo == s.settings.vehicleRepo { Image(systemName: "checkmark") }
                            }
                        }
                    }
                    Button("Refresh the OBDb list") { search(refresh: true) }.disabled(searching)
                    if !s.settings.vehicleRepo.isEmpty {
                        Button("Use generic OBD-II", role: .destructive) { s.genericVehicle(); message = "Generic OBD-II: standard PIDs only" }
                    }
                } header: { Text("Find your car in OBDb") } footer: {
                    Text("The search starts from the make in your VIN. A model's own file has its make-specific signals (DPF, EGT, oil…); \"all models\" is the make's shared file.")
                }
                Section("OBD adapter") {
                    Text(s.settings.adapterName.isEmpty ? "None chosen" : s.settings.adapterName)
                    Button(scanning ? "Stop scanning" : "Scan for adapters") {
                        scanning.toggle(); scanning ? s.ble.scan() : s.ble.stopScan()
                    }
                    if scanning {
                        ForEach(s.found.sorted { $0.rssi > $1.rssi }) { f in
                            Button("\(f.name)  (\(f.rssi) dBm)") {
                                s.settings.adapterId = f.id; s.settings.adapterName = f.name
                                scanning = false; s.ble.stopScan()
                                s.objectWillChange.send()
                            }
                        }
                    }
                    Toggle("Start when the car is on", isOn: $auto).onChange(of: auto) { _, v in s.settings.autoStart = v }
                }
                Section {
                    Picker("Poll mode", selection: $mode) { Text("Auto").tag("auto"); Text("Slots").tag("slots") }
                        .pickerStyle(.segmented).onChange(of: mode) { _, v in s.settings.pollMode = v }
                    if mode == "slots" {
                        Stepper("Fast slots per round: \(fast)", value: $fast, in: 1...4).onChange(of: fast) { _, v in
                            if v + medium > 5 { medium = 5 - v }
                            s.settings.fastSlots = v; s.settings.mediumSlots = medium
                        }
                        Stepper("Medium slots: \(medium)", value: $medium, in: 1...(5 - fast)).onChange(of: medium) { _, v in s.settings.mediumSlots = v }
                        Text("Slow slots: \(6 - fast - medium) of 6. A multi-PID batch counts as one slot.").font(.caption).foregroundStyle(.secondary)
                    }
                } header: { Text("Polling") } footer: {
                    Text("Auto polls each tier on a timer (fast 0.5 s, medium 5 s, slow 60 s). Slots gives each tier a fixed share of every 6 requests. Applies from the next connect.")
                }
                Section {
                    Text(s.planNote)
                    if !s.tiers.isEmpty { Text("Polling now: " + s.tiers).font(.caption).foregroundStyle(.secondary) }
                    Button("Import poll plan…") { importKind = "plan"; importing = true }
                    if let f = s.planFile {
                        ShareLink("Export poll plan", item: f)
                        Button("Remove this car's plan", role: .destructive) { s.removePlan(); message = "Poll plan removed" }
                    }
                } header: { Text("Poll plan") } footer: {
                    Text("Moves commands between fast, medium and slow. Import a carmonitor-pollplan-1 JSON (as the Android app exports), or touch and hold a signal in Live data. Kept per VIN; applies from the next connect.")
                }
                Section {
                    Text(s.sweepCount == 0 ? "No sweep hits for this car" : "\(s.sweepCount) sweep hits polled as raw candidates")
                    Button("Sync with Home Assistant") { Task { message = await s.syncWithHa() } }
                    Button("Import profile…") { importKind = "profile"; importing = true }
                } header: { Text("Sweep hits & sync") } footer: {
                    Text("The iPhone can't sweep for unknown DIDs itself. Sync shares sweep hits and the poll plan with Home Assistant (it also runs on each connect), so hits found by the Android app arrive here. Or import a profile or sweep file.")
                }
                Section {
                    Toggle("Log sweep hits", isOn: $logSweep).onChange(of: logSweep) { _, v in s.settings.logSweepHits = v }
                    Toggle("Unvalidated candidates", isOn: $candidates).onChange(of: candidates) { _, v in s.settings.candidates = v }
                } header: { Text("Options") } footer: {
                    Text("Sweep hits: poll unidentified DIDs for PID hunting (turn off for everyday drives: it frees the adapter for real signals). Candidates: unvalidated overlay DIDs as Home Assistant sensors. Both apply from the next connect.")
                }
                Section {
                    Button("Import overlay JSON…") { importKind = "overlay"; importing = true }
                    if s.hasUserOverlay { Button("Remove imported overlay", role: .destructive) { message = s.removeOverlay() } }
                    if let f = s.lastDrive { ShareLink("Export last drive (CSV)", item: f) }
                    if let g = s.lastTrack() { ShareLink("Export last GPS track (GPX)", item: g) }
                    ShareLink("Export app log", item: Session.logFile)
                } header: { Text("Data & logs") }
                Section {
                    Button("Rediscover supported signals") {
                        s.settings.setSupported(nil, for: s.settings.vehicleKey); message = "Discovery runs on the next connect"
                    }
                }
                if !message.isEmpty { Section { Text(message).font(.footnote) } }
            }
            .navigationTitle("Car")
            .fileImporter(isPresented: $importing, allowedContentTypes: [.json, .plainText, .data]) { r in
                switch r {
                case .success(let url): message = importKind == "profile" ? s.importProfile(url) : importKind == "overlay" ? s.importOverlay(url) : s.importPlan(url)
                case .failure(let e): message = e.localizedDescription
                }
            }
            .onAppear {
                year = s.settings.year; auto = s.settings.autoStart
                mode = s.settings.pollMode; fast = s.settings.fastSlots; medium = s.settings.mediumSlots
                tank = s.settings.tankLitres > 0 ? String(format: "%.0f", s.settings.tankLitres) : ""
                lambda = String(format: "%.1f", s.settings.assumedLambda)
                logSweep = s.settings.logSweepHits; candidates = s.settings.candidates
                if query.isEmpty { query = s.suggestedQuery }
            }
        }
    }

    private func search(refresh: Bool) {
        searching = true
        Task {
            do {
                results = try await s.searchVehicles(query, refresh: refresh)
                message = results.isEmpty ? "Nothing in OBDb matches \"\(query)\": try just the make" : ""
            } catch { message = error.localizedDescription }
            searching = false
        }
    }
}

// MARK: Home Assistant

struct HomeAssistantView: View {
    @EnvironmentObject var s: Session
    @State private var webhook = ""
    @State private var gps = true
    @State private var past = false
    @State private var mph = false
    @State private var gallons = false
    @State private var fahrenheit = false
    @State private var theme = "system"
    @State private var layout = "extended"
    @State private var uploading = false
    @State private var message = ""

    var body: some View {
        NavigationStack {
            Form {
                Section("Connection") {
                    StatusChip(text: s.connected ? "Connected" : "Not connected", on: s.connected)
                    SecureField("Webhook URL from the CarMonitor integration", text: $webhook)
                        .textInputAutocapitalization(.never).autocorrectionDisabled()
                        .onSubmit { s.settings.webhookUrl = webhook.trimmingCharacters(in: .whitespaces) }
                    Button("Save and test") {
                        s.settings.webhookUrl = webhook.trimmingCharacters(in: .whitespaces)
                        Task { message = await s.testWebhook() }
                    }
                }
                Section("Drives") {
                    if s.unsent > 0 {
                        Button(uploading ? "Uploading…" : "Upload drives (\(s.unsent))") {
                            uploading = true
                            Task { await s.uploadDrives(); uploading = false }
                        }.disabled(uploading)
                    } else {
                        Text("Every drive on the phone is in Home Assistant").foregroundStyle(.secondary)
                    }
                    Toggle("Upload past drives", isOn: $past).onChange(of: past) { _, v in s.settings.uploadPast = v }
                    Toggle("Record GPS", isOn: $gps).onChange(of: gps) { _, v in
                        s.settings.gps = v
                        if v { s.location.requestPermission() }
                    }
                    if gps {
                        Text(s.gpsAuth).font(.caption).foregroundStyle(.secondary)
                        if s.location.status != .authorizedAlways && s.location.status != .notDetermined {
                            Button("Open Settings") { if let u = URL(string: UIApplication.openSettingsURLString) { UIApplication.shared.open(u) } }
                        }
                    }
                }
                Section {
                    Picker("Speed & distance", selection: $mph) { Text("km/h").tag(false); Text("mph").tag(true) }
                        .pickerStyle(.segmented)
                        .onChange(of: mph) { _, v in s.settings.mph = v; s.objectWillChange.send() }
                    Picker("Fuel", selection: $gallons) { Text("Litres").tag(false); Text("Gallons").tag(true) }
                        .pickerStyle(.segmented)
                        .onChange(of: gallons) { _, v in s.settings.gallons = v; s.objectWillChange.send() }
                    Picker("Temperature", selection: $fahrenheit) { Text("°C").tag(false); Text("°F").tag(true) }
                        .pickerStyle(.segmented)
                        .onChange(of: fahrenheit) { _, v in s.settings.fahrenheit = v; s.objectWillChange.send() }
                } header: { Text("Units") } footer: { Text("Display only: Home Assistant always receives metric. Gallons show economy in UK mpg.") }
                Section("Appearance") {
                    Picker("Layout", selection: $layout) { Text("Extended").tag("extended"); Text("Compact").tag("compact") }
                        .pickerStyle(.segmented)
                        .onChange(of: layout) { _, v in s.settings.layout = v; s.objectWillChange.send() }
                    Picker("Theme", selection: $theme) { Text("System").tag("system"); Text("Light").tag("light"); Text("Dark").tag("dark") }
                        .pickerStyle(.segmented)
                        .onChange(of: theme) { _, v in s.settings.theme = v; s.objectWillChange.send() }
                }
                if !message.isEmpty { Section { Text(message).font(.footnote) } }
            }
            .navigationTitle("Home Assistant")
            .onAppear {
                webhook = s.settings.webhookUrl; gps = s.settings.gps; past = s.settings.uploadPast; mph = s.settings.mph
                gallons = s.settings.gallons; fahrenheit = s.settings.fahrenheit; theme = s.settings.theme; layout = s.settings.layout
            }
        }
    }
}

struct LogView: View {
    @EnvironmentObject var s: Session
    var body: some View {
        NavigationStack {
            ScrollView {
                Text(s.logLines.joined(separator: "\n")).font(.system(.caption, design: .monospaced))
                    .frame(maxWidth: .infinity, alignment: .leading).padding().textSelection(.enabled)
            }
            .navigationTitle("Log")
            .defaultScrollAnchor(.bottom)
            .toolbar { ShareLink(item: Session.logFile) }
        }
    }
}
