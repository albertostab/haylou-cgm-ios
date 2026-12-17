import CoreData
import Combine
import LoopKit
import GlookoServiceKit

// One-way observer. No pump manager, network callbacks or algorithm objects are retained.
@MainActor
final class TrioGlookoLink: ObservableObject {
    static let shared = TrioGlookoLink()
    private static let key = "TrioGlookoClassicEU.v1"
    private var service: GlookoService
    private var start: Date?
    @Published private(set) var busy = false
    @Published private(set) var enabled = false
    @Published private(set) var needsCode = false
    @Published private(set) var connected = false
    @Published private(set) var message = "Invio disattivato"
    @Published private(set) var lastSuccess: Date?
    @Published private(set) var sentCount = 0
    @Published private(set) var sentHours = 0
    @Published private(set) var fault = false

    struct Record: Codable, Equatable {
        let id: String
        let date: Date
        let end: Date
        let bolus: Bool
        let automatic: Bool?
        let units: Double
        init?(_ d: DoseEntry, after: Date, now: Date) {
            guard !d.isMutable, !d.manuallyEntered, d.startDate >= max(after, now.addingTimeInterval(-6 * 86400)),
                  d.endDate >= d.startDate, d.endDate <= now,
                  let sync = d.syncIdentifier, !sync.isEmpty,
                  let amount = d.deliveredUnits, amount.isFinite, amount >= 0 else { return nil }
            switch d.type {
            case .bolus:
                guard amount > 0, d.automatic != nil else { return nil }
                bolus = true
            case .tempBasal, .basal:
                guard d.endDate > d.startDate else { return nil }
                bolus = false
            default: return nil
            }
            id = sync
            date = d.startDate
            end = d.endDate
            automatic = d.automatic
            units = amount
        }
        // Match OmnipodKit's raw key including time; a stored programmed rate is never a dose.
        init?(podID: String, date: Date, end: Date, amount: Double,
              automatic: Bool?, bolus: Bool, until: Date) {
            guard amount.isFinite, amount >= 0, date < until, end <= until,
                  bolus ? (amount > 0 && automatic != nil && date == end) : end > date,
                  podID.count >= 20, podID.count <= 256, podID.count.isMultiple(of: 2),
                  podID.utf8.allSatisfy({ (48...57).contains($0) || (65...70).contains($0) || (97...102).contains($0) }) else { return nil }
            var bytes = [UInt8]()
            var cursor = podID.startIndex
            while cursor < podID.endIndex {
                let next = podID.index(cursor, offsetBy: 2)
                guard let byte = UInt8(podID[cursor..<next], radix: 16) else { return nil }
                bytes.append(byte)
                cursor = next
            }
            guard let raw = String(bytes: bytes, encoding: .utf8) else { return nil }
            let parts = raw.split(separator: " ")
            guard parts.count == 3, parts[0] == (bolus ? "bolus" : "tempBasal"),
                  let declared = Double(parts[1]), declared.isFinite, declared >= 0,
                  !bolus || amount <= declared + 0.000001,
                  let stamp = ISO8601DateFormatter().date(from: String(parts[2])),
                  abs(stamp.timeIntervalSince(date)) < 1 else { return nil }
            self.id = podID
            self.date = date
            self.end = end
            self.units = amount
            self.bolus = bolus
            self.automatic = automatic
        }
        var entry: DoseEntry {
            DoseEntry(type: bolus ? .bolus : .tempBasal, startDate: date, endDate: end,
                      value: bolus ? units : units * 3600 / end.timeIntervalSince(date),
                      unit: bolus ? .units : .unitsPerHour, deliveredUnits: units,
                      syncIdentifier: id, automatic: automatic)
        }
    }

    struct History {
        var items = [String: Record]()
        var skipped = 0
        var conflicts = false
        var slots = [String:String]()
        var from = Date.distantPast
        var until = Date.distantPast
        var boluses: Int { items.values.filter { $0.bolus && $0.automatic == false }.count }
        var micro: Int { items.values.filter { $0.bolus && $0.automatic == true }.count }
        var spans: Int { items.values.filter { !$0.bolus }.count }
        mutating func add(_ r: Record) {
            let slot = (r.bolus ? "B" : "T") + String(r.date.timeIntervalSince1970)
            if let other = slots[slot], other != r.id { conflicts = true; return }
            if let existing = items[r.id], existing != r { conflicts = true; return }
            slots[slot] = r.id
            items[r.id] = r
        }
    }

    @Published private(set) var history: History?
    @Published private(set) var reading = false
    @Published private(set) var historyStatus = ""
    private var readingID = UUID()

    #if canImport(CoreData) && !OFFLINE_TEST
    func preview(_ day: Date, through last: Date) async {
        guard !busy, !reading, !fault, connected else { return }
        let cal = Calendar.current
        let from = cal.startOfDay(for: day)
        guard let next = cal.date(byAdding: .day, value: 1, to: cal.startOfDay(for: last)) else { return }
        let until = min(next, start ?? Date())
        history = nil
        guard from < until else { historyStatus = "Intervallo vuoto o già coperto dall’invio automatico."; return }
        let requestID = UUID()
        readingID = requestID
        reading = true
        historyStatus = "Lettura locale in corso"
        defer { if readingID == requestID { reading = false } }
        let context = CoreDataStack.shared.newTaskContext()
        do {
            let review = try await context.perform { () throws -> History in
                let request = NSFetchRequest<PumpEventStored>(entityName: "PumpEventStored")
                request.predicate = NSPredicate(format: "timestamp >= %@ AND timestamp < %@", from as NSDate, until as NSDate)
                request.includesPendingChanges = false
                request.fetchBatchSize = 250
                request.relationshipKeyPathsForPrefetching = ["bolus", "tempBasal"]
                var batch = History()
                batch.from = from
                batch.until = until
                for event in try context.fetch(request) {
                    guard event.bolus != nil || event.tempBasal != nil else { continue }
                    guard !event.isMutable, let sync = event.syncIdentifier,
                          let timestamp = event.timestamp else { batch.skipped += 1; continue }
                    let row: Record?
                    if let b = event.bolus, event.tempBasal == nil, !b.isExternal,
                       let amount = b.amount?.doubleValue, let programmed = b.programmedAmount?.doubleValue,
                       programmed.isFinite, programmed > 0, amount <= programmed {
                        row = Record(podID: sync, date: timestamp, end: timestamp, amount: amount,
                                     automatic: b.isSMB, bolus: true, until: until)
                    } else if let basal = event.tempBasal, event.bolus == nil,
                              let amount = basal.deliveredUnits?.doubleValue,
                              let begin = basal.startDate, let finish = basal.endDate, begin >= from {
                        row = Record(podID: sync, date: begin, end: finish, amount: amount,
                                     automatic: nil, bolus: false, until: until)
                    } else { row = nil }
                    if let row = row { batch.add(row) } else { batch.skipped += 1 }
                }
                return batch
            }
            guard readingID == requestID, connected else { return }
            history = review
            historyStatus = review.conflicts ? "Eventi in conflitto. Invio bloccato." : "Anteprima locale. Nessun dato storico inviato."
        } catch { historyStatus = "Lettura dello storico non riuscita." }
    }
    #endif

    func discardPreview() {
        readingID = UUID()
        reading = false
        history = nil
        historyStatus = ""
    }

    func submitReviewed(_ reviewed: History) {
        guard !busy, !reading, !fault, connected, enabled, !reviewed.conflicts, !reviewed.items.isEmpty,
              reviewed.until <= (start ?? Date()), reviewed.from < reviewed.until else { return }
        var combined = History()
        for r in queue.records.values { combined.add(r) }
        for r in reviewed.items.values {
            guard r.date >= reviewed.from, r.end <= reviewed.until else { return }
            combined.add(r)
        }
        guard !combined.conflicts else { historyStatus = "Conflitto con la coda. Nessun invio."; return }
        queue.records = combined.items
        guard save() else { return }
        history = nil
        historyStatus = "Storico in coda. Verifica gli eventi nel portale."

        flush()
    }
    private struct Queue: Codable {
        var records = [String: Record]()
        var sent = Set<String>()
        var hours = Set<Date>()
        var conflict = false
    }
    private var queue = Queue()
    private var queueURL: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Glooko-" + service.configuration.id + ".json")
    }
    private static func make() -> GlookoService {
        let s = GlookoService(hostIdentifier: "org.nightscout.Trio", hostVersion: "1.0.2-history")
        s.configuration.variant = .classic
        s.configuration.classicRegion = .eu
        return s
    }
    private init() {
        let prefs = UserDefaults.standard
        if let state = prefs.dictionary(forKey: Self.key),
           let saved = GlookoService(rawState: state),
           saved.configuration.variant == .classic, saved.configuration.classicRegion == .eu {
            service = saved
            connected = saved.isAuthenticated
            start = prefs.object(forKey: Self.key + ".start") as? Date
            enabled = connected && start != nil
            if FileManager.default.fileExists(atPath: queueURL.path) {
                do { queue = try JSONDecoder().decode(Queue.self, from: Data(contentsOf: queueURL)) }
                catch { stopForReview(); return }
            } else if enabled { stopForReview(); return }
            if queue.conflict { stopForReview(); return }
            message = enabled ? "In attesa di eventi definitivi" : "In pausa"
        } else { service = Self.make() }
    }
    private func stopForReview() {
        enabled = false
        fault = true
        UserDefaults.standard.removeObject(forKey: Self.key + ".start")
        message = "Archivio non leggibile o eventi discordanti. Invio bloccato."
    }
    private func save() -> Bool {
        do {
            try FileManager.default.createDirectory(at: queueURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            try JSONEncoder().encode(queue).write(to: queueURL, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
            return true
        } catch { stopForReview(); return false }
    }
    func login(_ email: String, _ password: String, _ code: String) async {
        guard !busy, !connected else { return }
        busy = true
        defer { busy = false }
        do {
            if needsCode { try await service.verifyClassicTwoFactor(code: code) }
            else { try await service.connectClassic(email: email, password: password) }
            needsCode = false
            connected = service.isAuthenticated
            guard connected else { message = "Verifica il portachiavi"; return }
            UserDefaults.standard.set(service.rawState, forKey: Self.key)
            message = "Account collegato. Invio disattivato."
        } catch GlookoAPIError.twoFactorRequired {
            needsCode = true
            message = "Inserisci il codice di verifica"
        } catch { message = "Accesso non riuscito. Controlla account e connessione." }
    }
    func activate() {
        guard !busy, connected, !fault, !enabled else { return }
        retryAfter = .distantPast
        discardPreview()
        queue = Queue()
        guard save() else { return }
        start = Date()
        UserDefaults.standard.set(start, forKey: Self.key + ".start")
        enabled = true
        message = "Attivo per i nuovi eventi"
    }
    func disconnect() {
        guard !busy else { return }
        enabled = false
        UserDefaults.standard.removeObject(forKey: Self.key + ".start")
        UserDefaults.standard.removeObject(forKey: Self.key)
        discardPreview()
        try? FileManager.default.removeItem(at: queueURL)
        service.signOut()
        service = Self.make()
        start = nil
        queue = Queue()
        fault = false
        connected = false
        needsCode = false
        lastSuccess = nil
        sentCount = 0
        sentHours = 0
        message = "Disconnesso"
    }

    func observe(_ events: [NewPumpEvent]) {
        guard enabled, !fault, let start = start else { return }
        let now = Date()
        for event in events {
            guard let dose = event.dose, let record = Record(dose, after: start, now: now) else { continue }
            // A re-keyed bolus must not become a second dose. Never guess which
            // record is correct if two identifiers point to the same start.
            let changed = queue.records[record.id].map { $0 != record } ?? false
            let ambiguous = record.bolus && queue.records.values.contains {
                $0.bolus && $0.date == record.date && $0.id != record.id
            }
            if changed || ambiguous {
                queue.conflict = true
                _ = save()
                stopForReview()
                return
            }
            queue.records[record.id] = record
        }
        guard save() else { return }
        flush()
    }
    private var retryAfter = Date.distantPast
    func retry() {
        guard !busy, enabled, !fault else { return }
        retryAfter = .distantPast
        flush()
    }
    func flush() {
        let now = Date()
        guard enabled, !busy, !fault, now >= retryAfter, service.configuration.variant == .classic,
              service.configuration.classicRegion == .eu else { return }
        let pending = queue.records.values.filter { $0.bolus && !queue.sent.contains($0.id) }
            .sorted { $0.date < $1.date }.prefix(50)
        let spans = queue.records.values.filter { !$0.bolus }.sorted { $0.date < $1.date }
        // Never fill missing time using the user's programmed profile.
        var basal = [DoseEntry]()
        var keys = Set<Date>()
        if !spans.isEmpty {

            var grouped = [Double: [Record]]()
            for span in spans {
                var bucket = floor(span.date.timeIntervalSince1970 / 3600) * 3600
                guard span.end.timeIntervalSince(span.date) <= 86400 else { stopForReview(); return }
                while bucket < span.end.timeIntervalSince1970 {
                    grouped[bucket, default: []].append(span)
                    bucket += 3600
                }
            }
            let candidateHours = grouped.keys
            for stamp in candidateHours.sorted() {
                let h = Date(timeIntervalSince1970: stamp)
                if h.addingTimeInterval(4500) > now || keys.count >= 24 { break }
                let end = h.addingTimeInterval(3600)

                if queue.hours.contains(h) { continue }
                let pieces = grouped[stamp] ?? []
                guard pieces.first?.date == h, pieces.last?.end == end,
                      zip(pieces, pieces.dropFirst()).allSatisfy({ $0.0.end == $0.1.date }) else { continue }
                let amount = pieces.reduce(0.0) { $0 + $1.units }
                guard amount > 0 else { continue }
                basal.append(DoseEntry(type: .basal, startDate: h, endDate: end, value: amount,
                                       unit: .unitsPerHour, deliveredUnits: amount))
                keys.insert(h)
            }
        }
        guard !basal.isEmpty || !pending.isEmpty else {
            if !historyStatus.isEmpty && history == nil { historyStatus = "Coda elaborata. Le ore incomplete restano escluse. Verifica gli invii nel portale." }
            return
        }
        busy = true
        let sentIDs = pending.map(\.id)
        let sentKeys = keys
        service.uploadPumpSnapshot(basal: basal, boluses: pending.map(\.entry), carbs: [], now: now) { result in
            Task { @MainActor in
                self.busy = false
                guard !self.fault else { return }
                if case .success(true) = result {
                    self.queue.sent.formUnion(sentIDs)
                    self.queue.hours.formUnion(sentKeys)
                    let cutoff = now.addingTimeInterval(-365 * 86400)
                    self.queue.records = self.queue.records.filter { _, r in
                        r.end >= cutoff || !r.bolus || !self.queue.sent.contains(r.id)
                    }



                    guard self.save() else { return }
                    self.sentCount += sentIDs.count
                    self.sentHours += sentKeys.count
                    self.lastSuccess = Date()
                    self.message = "Invio accettato. Verifica il report Glooko."
                    self.flush()
                } else {
                    self.retryAfter = Date().addingTimeInterval(900)
                    self.message = "Invio fallito. Nuovo tentativo con un evento dopo 15 minuti."
                }
            }
        }
    }
}

struct TrioGlookoSettings: View {
    @ObservedObject private var link = TrioGlookoLink.shared
    @State private var email = ""
    @State private var password = ""
    @State private var code = ""
    @State private var confirm = false
    @State private var firstDay = Calendar.current.date(byAdding: .day, value: -7, to: Date()) ?? Date()
    @State private var lastDay = Date()
    @State private var checked = false
    @State private var confirmHistory = false
    var body: some View {
        Form {
            Section("Glooko Classic · Europa") {
                Text("Integrazione sperimentale indipendente. L’invio automatico riguarda solo i nuovi boli e microboli definitivi e le ore basali interamente documentate. Le basali possono mancare del tutto. Non usare i totali per decidere dosi.")
                Text("Nessuna glicemia, nessun carboidrato, nessun comando alla pompa.")
                Text(link.message).bold()
                if let date = link.lastSuccess {
                    Text(date, style: .time)
                    Text("Boli inviati in questa sessione: \(link.sentCount). Ore basali: \(link.sentHours).")
                }
            }
            Section {
                if !link.connected {
                    if link.needsCode {
                        SecureField("Codice di verifica", text: $code).textContentType(.oneTimeCode)
                    } else {
                        TextField("Email Glooko", text: $email).keyboardType(.emailAddress).textInputAutocapitalization(.never).autocorrectionDisabled()
                        SecureField("Password", text: $password).textContentType(.password)
                    }
                    Button("Accedi a Glooko") {
                        Task { await link.login(email, password, code); password = ""; code = "" }
                    }.disabled(link.needsCode ? code.isEmpty : email.isEmpty || password.isEmpty)
                } else if !link.enabled && !link.fault {
                    Button("Attiva invio automatico") { confirm = true }
                }
                if link.connected || link.needsCode || link.fault {
                    Button("Disconnetti e cancella coda locale", role: .destructive) {
                        link.disconnect(); email = ""; password = ""; code = ""
                    }
                }
            }.disabled(link.busy)
            Text("Credenziali nel Portachiavi. La disconnessione non elimina i dati già inviati.")
            historySection
        }
        .navigationTitle("Glooko · Storico e nuovi eventi")
        .confirmationDialog("Usa solo un account di prova separato dal centro. L’invio dello storico richiede una conferma separata.", isPresented: $confirm, titleVisibility: .visible) {
            Button("Avvia invio dei nuovi eventi") { link.activate() }
        }
    }
    @ViewBuilder private var historySection: some View {
            if link.connected && !link.fault {
                Section("Storico di Trio · prova") {
                    Text("Solo account di prova separato dal centro. Lo storico termina all’attivazione dell’invio automatico. I boli registrati possono coincidere con il programmato anche se manca la conferma. Non inviare dosi incerte.")
                    DatePicker("Dal", selection: $firstDay, in: ...Date(), displayedComponents: .date)
                    DatePicker("Al", selection: $lastDay, in: ...Date(), displayedComponents: .date)
                    Button("Leggi storico da Trio") {
                        checked = false
                        Task { await link.preview(firstDay, through: lastDay) }
                    }.disabled(link.reading || link.busy)
                    Text(link.historyStatus)
                    if let review = link.history {
                        Text("Boli \(review.boluses) · SMB \(review.micro) · Intervalli basali \(review.spans) · Scartati \(review.skipped)")
                        Text("Gli intervalli non equivalgono a ore inviabili. Sono ammesse solo ore complete. Non viene sottratta l’insulina già caricata da altri dispositivi.")
                        NavigationLink("Controlla eventi") {
                            List(review.items.values.sorted { $0.date > $1.date }, id: \.id) { item in
                                VStack(alignment: .leading) {
                                    Text(item.date.formatted(date: .abbreviated, time: .standard))
                                    Text(item.bolus ? (item.automatic == true ? "SMB" : "Bolo") : "Intervallo basale")
                                    Text("\(item.units, specifier: "%.3f") U registrate")
                                }
                            }.navigationTitle("Eventi da verificare")
                        }
                        if !link.enabled { Text("Solo anteprima. Dopo l’attivazione rileggi lo storico per includere il periodo fino all’avvio.") }
                        if link.enabled && !review.conflicts && !review.items.isEmpty {
                            Toggle("Account di prova separato. Ho verificato dosi e assenza di doppioni.", isOn: $checked)
                            Button("Invia storico verificato") { confirmHistory = true }
                                .disabled(!checked || link.busy || link.reading)
                                .confirmationDialog("Inviare gli eventi verificati al profilo di prova Glooko?", isPresented: $confirmHistory) {
                                    Button("Conferma invio storico") {
                                        guard checked, let current = link.history else { return }
                                        link.submitReviewed(current)
                                        checked = false
                                    }
                                }
                        }
                    }
                    Button("Riprova coda salvata") { link.retry() }.disabled(link.busy || link.reading)
                }
                .onChange(of: firstDay) { _, _ in link.discardPreview(); checked = false }
                .onChange(of: lastDay) { _, _ in link.discardPreview(); checked = false }
            }
    }
}
