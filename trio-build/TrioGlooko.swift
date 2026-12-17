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
        var entry: DoseEntry {
            DoseEntry(type: bolus ? .bolus : .tempBasal, startDate: date, endDate: end,
                      value: bolus ? units : units * 3600 / end.timeIntervalSince(date),
                      unit: bolus ? .units : .unitsPerHour, deliveredUnits: units,
                      syncIdentifier: id, automatic: automatic)
        }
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
        let s = GlookoService(hostIdentifier: "org.nightscout.Trio", hostVersion: "1.0.2-lab")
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
        if let first = spans.first {
            var h = Date(timeIntervalSince1970: ceil(first.date.timeIntervalSince1970 / 3600) * 3600)
            while h.addingTimeInterval(4500) <= now && keys.count < 24 {
                let end = h.addingTimeInterval(3600)
                defer { h = end }
                if queue.hours.contains(h) { continue }
                let pieces = spans.filter { $0.date < end && $0.end > h }
                guard pieces.first?.date == h, pieces.last?.end == end,
                      zip(pieces, pieces.dropFirst()).allSatisfy({ $0.0.end == $0.1.date }) else { continue }
                let amount = pieces.reduce(0.0) { $0 + $1.units }
                guard amount > 0 else { continue }
                basal.append(DoseEntry(type: .basal, startDate: h, endDate: end, value: amount,
                                       unit: .unitsPerHour, deliveredUnits: amount))
                keys.insert(h)
            }
        }
        guard !basal.isEmpty || !pending.isEmpty else { return }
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
                    let cutoff = now.addingTimeInterval(-7 * 86400)
                    self.queue.records = self.queue.records.filter { _, r in
                        r.end >= cutoff || (r.bolus && !self.queue.sent.contains(r.id))
                    }
                    let retained = Set(self.queue.records.keys)
                    self.queue.sent.formIntersection(retained)
                    self.queue.hours = self.queue.hours.filter { $0 >= cutoff }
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
    var body: some View {
        Form {
            Section("Glooko Classic · Europa") {
                Text("Integrazione sperimentale indipendente. Invia solo i nuovi boli e microboli definitivi e le ore basali interamente documentate. Le basali possono mancare del tutto. Non usare i totali per decidere dosi.")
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
            Text("Le credenziali sono conservate nel Portachiavi. La disconnessione non rimuove i dati già inviati a Glooko.")
        }
        .navigationTitle("Glooko · Test")
        .confirmationDialog("I dati saranno inviati al tuo account Glooko e potranno essere visibili al centro. Evita fonti di insulina duplicate.", isPresented: $confirm, titleVisibility: .visible) {
            Button("Invia solo i nuovi eventi") { link.activate() }
        }
    }
}
