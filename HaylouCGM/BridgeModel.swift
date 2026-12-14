import Foundation
import SwiftUI
import CoreBluetooth
import UIKit
import BackgroundTasks
/// Prototipo NON medicale: il watch non comunica l'effettivo aggiornamento del display.
/// iOS non garantisce polling a intervalli fissi in background.
final class BridgeModel: NSObject, ObservableObject, CBCentralManagerDelegate, CBPeripheralDelegate {
    static let shared = BridgeModel()
    static let refreshID = "it.albertostabile.haylou-cgm.refresh"
    @Published var nightscoutURL: String = ""
    @Published var token: String = ""
    @Published var nightscoutStatus = "Da verificare"
    @Published var bluetoothStatus = "Bluetooth non inizializzato"
    @Published var automatic = false
    @Published var scanResults: [CBPeripheral] = []
    @Published var latest: Reading?
    @Published var lastQueued: Date?
    @Published var lastQueuedReading: Int64 = 0
    @Published var lastReply = "Nessuna risposta ricevuta"
    @Published var weatherStatus = "Nessuna risposta meteo in questa sessione"
    private var delivery = WeatherDelivery()
    private var forceNextFresh = false
    @Published var diagnostic = "Avvia dall'iPhone con Bluetooth acceso"
    @Published var lastNightscoutCheck: Date?
    @Published var lastNightscoutSuccess: Date?
    @Published var lastBLEEvent: Date?
    @Published var lastBLEEventKind = "Nessun evento BLE ricevuto"
    @Published var backgroundBLEWakeCount = 0
    @Published var eventLog: [String] = []
    struct Reading {
        let value: Int
        let timestampMS: Int64
        let direction: String
        var date: Date { Date(timeIntervalSince1970: TimeInterval(timestampMS) / 1000) }
        var ageSeconds: TimeInterval { Date().timeIntervalSince(date) }
        var fresh: Bool { ageSeconds >= -120 && ageSeconds <= 720 }
        var approx: WeatherCodec.Approximation? { WeatherCodec.approximate(value) }
    }
    private struct NightscoutEntry: Decodable {
        let sgv: Int?
        let date: Int64?
        let direction: String?
        let type: String?
    }
    private let live = LiveSession()
    @Published private(set) var liveEnabled = UserDefaults.standard.object(forKey: "rt2-live-opt-in") as? Bool ?? false
    private var streamSummary = BLEStreamSummary()
    private var lastTimer: Date?

    func setLiveEnabled(_ enabled: Bool) {
        liveEnabled = enabled
        UserDefaults.standard.set(enabled, forKey: "rt2-live-opt-in")
        if enabled { startLiveIfReady() } else { live.stop() }
    }

    private func startLiveIfReady() {
        guard automatic, liveEnabled, central != nil, appInForeground else { return }
        live.start(log: recordEvent)
    }

    private var accessoryCoordinator: AnyObject?
    private var eventStreams: [String: WatchEventStream] = [:]
    private var lastFindPhoneCheck: Date?
    private var pendingServices = Set<CBUUID>()
    private var notificationRetries: [String: Int] = [:]
    private var central: CBCentralManager!
    private var activePeripheral: CBPeripheral?
    private var writeCharacteristic: CBCharacteristic?
    private var timer: Timer?
    private var inFlight = false
    private var backgroundLease: UIBackgroundTaskIdentifier = .invalid
    private var requestGeneration = UUID()
    private var requestStarted: Date?
    private var requestCompletions: [(Bool) -> Void] = []
    private var scanID = UUID()
    private var discoveryID = UUID()
    private var discovering = false
    private var readyHandled = false
    private var subscriptions = Set<String>()
    private var reconnectAttempt = 0
    private var retryWork: DispatchWorkItem?
    private var requestTask: URLSessionDataTask?
    private var appInForeground = false
    private static let eventDateFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "dd/MM HH:mm:ss"
        f.timeZone = TimeZone(identifier: "Europe/Rome")
        return f
    }()
    func recordEvent(_ event: String) {
        let line = "\(Self.eventDateFormatter.string(from: Date())) · \(event)"
        eventLog.insert(line, at: 0)
        if eventLog.count > 2000 { eventLog = Array(eventLog.prefix(2000)) }
        UserDefaults.standard.set(eventLog, forKey: "background-event-log")
    }
    var diagnosticExport: String {
        "Haylou CGM v0.5.2 RT2; display never confirmed; age of last queued reading: \(lastQueuedReading > 0 ? String(Int(Date().timeIntervalSince1970 - Double(lastQueuedReading) / 1000)) : "unknown") seconds\n" + eventLog.reversed().joined(separator: "\n")
    }
    private func endLease() {
        guard backgroundLease != .invalid else { return }
        UIApplication.shared.endBackgroundTask(backgroundLease); backgroundLease = .invalid
    }
    func cancelRefresh(ifGeneration expected: UUID? = nil) {
        if let expected = expected, expected != requestGeneration { return }
        forceNextFresh = false
        requestGeneration = UUID()
        requestTask?.cancel(); requestTask = nil; inFlight = false; requestStarted = nil
        let callbacks = requestCompletions; requestCompletions = []
        endLease()
        callbacks.forEach { $0(false) }
        recordEvent("BG task expired: network cancellation requested")
    }
    private func finishRefresh(_ success: Bool) {
        forceNextFresh = false
        inFlight = false; requestStarted = nil; requestTask = nil
        let callbacks = requestCompletions; requestCompletions = []
        endLease()
        callbacks.forEach { $0(success) }
    }
    private func discoverOnce(_ peripheral: CBPeripheral) {
        guard peripheral.identifier == activePeripheral?.identifier,
              peripheral.state == .connected, !discovering, !readyHandled else { return }
        discovering = true
        recordEvent("BLE discover services on authorized RT2 only")
        let id = UUID()
        discoveryID = id
        peripheral.discoverServices(nil)
        DispatchQueue.main.asyncAfter(deadline: .now() + 20) { [weak self, weak peripheral] in
            guard let self, let peripheral, self.discoveryID == id, self.discovering,
                  self.activePeripheral === peripheral, peripheral.state == .connected else { return }
            self.recordEvent("RT2 GATT timeout, retry with backoff")
            self.resetGATT()
            self.retryConnection()
            self.central.cancelPeripheralConnection(peripheral)
        }
    }
    private func resetGATT() {
        discovering = false; readyHandled = false; subscriptions.removeAll(); pendingServices.removeAll(); notificationRetries.removeAll(); eventStreams.removeAll(); writeCharacteristic = nil
    }
    private func retryConnection(immediate: Bool = false) {
        guard automatic, central != nil, central.state == .poweredOn, retryWork == nil else { return }
        if immediate && reconnectAttempt == 0 {
            reconnectAttempt = 1
            recordEvent("BLE immediate reconnect: leave pending request with iOS before suspension")
            restoreKnownDevice()
            return
        }
        let delay = SyncPolicy.retryDelay(reconnectAttempt)
        reconnectAttempt += 1
        recordEvent("BLE retry scheduled in \(Int(delay))s; execution subject to iOS suspension")
        let work = DispatchWorkItem { [weak self] in
            guard let self = self else { return }
            self.retryWork = nil
            self.restoreKnownDevice()
        }
        retryWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }
    var isConnected: Bool { activePeripheral?.state == .connected && writeCharacteristic != nil }
    private override init() {
        super.init()
        nightscoutURL = UserDefaults.standard.string(forKey: "nightscout-url") ?? nightscoutURL
        token = KeychainStore.load()
        automatic = UserDefaults.standard.bool(forKey: "automatic-enabled")
        if !liveEnabled { live.stop() }
        lastNightscoutCheck = UserDefaults.standard.object(forKey: "last-nightscout-check") as? Date
        lastNightscoutSuccess = UserDefaults.standard.object(forKey: "last-nightscout-success") as? Date
        lastBLEEvent = UserDefaults.standard.object(forKey: "last-ble-event") as? Date
        backgroundBLEWakeCount = UserDefaults.standard.integer(forKey: "background-ble-wake-count")
        eventLog = UserDefaults.standard.stringArray(forKey: "background-event-log") ?? []
        lastQueuedReading = Int64(UserDefaults.standard.object(forKey: "last-queued-ms") as? Int ?? 0)
        if let t = UserDefaults.standard.object(forKey: "last-queued-at") as? Date { lastQueued = t }
        if #available(iOS 18.0, *), supportsAccessorySetup {
            accessoryCoordinator = RT2AccessorySetup(log: { [weak self] in self?.recordEvent($0) }, selected: { [weak self] id in
                guard let self = self else { return }
                let previous = UserDefaults.standard.string(forKey: "rt2-identifier")
                guard previous == nil || previous == id.uuidString else {
                    self.recordEvent("Accessory selection differs from saved RT2; keep current device"); return
                }
                UserDefaults.standard.set(id.uuidString, forKey: "rt2-identifier")
                self.recordEvent("RT2 authorized through AccessorySetupKit")
                self.initializeCentralIfNeeded()
                self.restoreKnownDevice()
            })
        }
        if !supportsAccessorySetup { initializeCentralIfNeeded() }
        else { bluetoothStatus = "Autorizza RT2 con iOS per iniziare" }
        restartTimerIfNeeded()
    }
    var supportsAccessorySetup: Bool {
        guard #available(iOS 18.0, *) else { return false }
        return Bundle.main.object(forInfoDictionaryKey: "NSAccessorySetupKitSupports") != nil
    }
    private func initializeCentralIfNeeded() {
        guard central == nil else { return }
        central = CBCentralManager(delegate: self, queue: .main,
            options: [CBCentralManagerOptionRestoreIdentifierKey: "haylou-cgm-corebluetooth"])
    }
    func authorizeAccessory() {
        guard UIApplication.shared.applicationState == .active else { return }
        if #available(iOS 18.0, *), let setup = accessoryCoordinator as? RT2AccessorySetup {
            central?.stopScan()
            setup.showPicker()
        }
    }
    func clearEventLog() {
        streamSummary = BLEStreamSummary()
        eventLog = []; UserDefaults.standard.removeObject(forKey: "background-event-log")
        recordEvent("New physical test; v0.5.2; iOS \(UIDevice.current.systemVersion); background refresh=\(UIApplication.shared.backgroundRefreshStatus.rawValue); low power=\(ProcessInfo.processInfo.isLowPowerModeEnabled)")
    }
    func saveSettings() {
        let normalized = nightscoutURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: normalized), url.scheme == "https",
              url.host != nil, url.user == nil, url.password == nil,
              url.query == nil, url.fragment == nil else {
            nightscoutStatus = "URL Nightscout non valido: serve HTTPS"
            return
        }
        nightscoutURL = normalized.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        UserDefaults.standard.set(nightscoutURL, forKey: "nightscout-url")
        guard KeychainStore.save(token.trimmingCharacters(in: .whitespacesAndNewlines)) else {
            nightscoutStatus = "Impossibile salvare il token nel portachiavi"
            return
        }
        nightscoutStatus = "Configurazione salvata sul dispositivo"
    }
    func setAutomatic(_ enabled: Bool) {
        automatic = enabled
        UserDefaults.standard.set(enabled, forKey: "automatic-enabled")
        restartTimerIfNeeded()
        if enabled {
            diagnostic = "Sessione abilitata; iOS può sospendere il polling a schermo bloccato"
            recordEvent("Invio automatico attivato")
            startLiveIfReady()
            restoreKnownDevice()
            refreshNow(reason: "automatic enabled")
            AppDelegate.scheduleBackgroundRefresh()
        } else {
            live.stop()
            cancelRefresh()
            retryWork?.cancel(); retryWork = nil
            BGTaskScheduler.shared.cancel(taskRequestWithIdentifier: Self.refreshID)
            diagnostic = "Invio automatico disattivato. Il watch potrebbe mostrare l'ultimo valore."
            recordEvent("Invio automatico disattivato")
        }
    }
    private func restartTimerIfNeeded() {
        timer?.invalidate()
        timer = nil
        guard automatic else { return }
        let newTimer = Timer(timeInterval: 60, repeats: true) { [weak self] _ in
            // This timer only runs when iOS already grants execution.
            guard let self = self, self.automatic else { return }
            let now = Date()
            let active = UIApplication.shared.applicationState == .active
            guard active || (self.liveEnabled && self.live.running) else { return }
            let gap = self.lastTimer.map { Int(now.timeIntervalSince($0)) } ?? 0
            self.lastTimer = now
            self.recordEvent("Timer gap=\(gap)s foreground=\(active)")
            guard active || RefreshPolicy.bleCheckDue(lastSuccess: self.lastNightscoutSuccess,
                                            lastAttempt: self.lastNightscoutCheck, now: now) else { return }
            self.refreshNow(reason: active ? "foreground timer" : "timer during granted runtime")
        }
        RunLoop.main.add(newTimer, forMode: .common)
        timer = newTimer
    }
    func handleForeground(_ foreground: Bool) {
        guard appInForeground != foreground else { return }
        appInForeground = foreground
        restartTimerIfNeeded()
        if foreground {
            diagnostic = "In primo piano: controllo immediato Nightscout"
            recordEvent("App in primo piano")
            startLiveIfReady()
            if automatic { refreshNow(reason: "foreground") }
        } else {
            diagnostic = "In background: aggiornamenti solo se iOS concede esecuzione"
            recordEvent("App inattiva/background, Live Activity=\(live.running)")
            if automatic { AppDelegate.scheduleBackgroundRefresh() }
        }
    }
    /// Chiamato anche da BGAppRefreshTask quando iOS decide di concederlo.
    func refreshNow(reason: String = "manuale/timer", completion: @escaping (Bool) -> Void = { _ in }) {
        if automatic, retryWork == nil { restoreKnownDevice() }
        if inFlight, Date().timeIntervalSince(requestStarted ?? .distantPast) > 30 {
            recordEvent("Nightscout abandoned request replaced after elapsed deadline")
            cancelRefresh()
        }
        guard !inFlight else {
            requestCompletions.append(completion)
            recordEvent("Nightscout trigger joined active request: \(reason)"); return
        }
        let gap = lastNightscoutCheck.map { Int(Date().timeIntervalSince($0)) } ?? 0
        recordEvent("Nightscout intervallo=\(gap)s")
        lastNightscoutCheck = Date()
        UserDefaults.standard.set(lastNightscoutCheck, forKey: "last-nightscout-check")
        recordEvent("Nightscout: controllo (\(reason))")
        guard let base = URL(string: nightscoutURL), base.scheme == "https", base.host != nil,
              base.user == nil, base.password == nil,
              base.query == nil, base.fragment == nil else {
            nightscoutStatus = "Indirizzo HTTPS non valido"
            completion(false); return
        }
        inFlight = true
        requestStarted = Date(); requestGeneration = UUID()
        let generation = requestGeneration
        backgroundLease = UIApplication.shared.beginBackgroundTask(withName: "Nightscout to RT2") { [weak self] in
            DispatchQueue.main.async { self?.recordEvent("Finite background execution expired"); self?.cancelRefresh(ifGeneration: generation) }
        }
        recordEvent("Nightscout request execution state=\(UIApplication.shared.applicationState.rawValue); finite lease=\(backgroundLease != .invalid)")
        requestCompletions.append(completion)
        var components = URLComponents(url: base.appendingPathComponent("api/v1/entries/sgv.json"), resolvingAgainstBaseURL: false)
        var items = [URLQueryItem(name: "count", value: "3")]
        if !token.isEmpty { items.append(URLQueryItem(name: "token", value: token)) }
        components?.queryItems = items
        guard let apiURL = components?.url else {
            finishRefresh(false); return
        }
        var request = URLRequest(url: apiURL, cachePolicy: .reloadIgnoringLocalCacheData,
                                 timeoutInterval: UIApplication.shared.applicationState == .active ? 25 : 15)
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        // Non stampare mai request.url: contiene il token nell'eventuale query.
        requestTask = URLSession.shared.dataTask(with: request) { [weak self] data, response, error in
            DispatchQueue.main.async {
                guard let self = self else { return }
                guard generation == self.requestGeneration else { return }
                if let error = error {
                    self.nightscoutStatus = "Connessione Nightscout fallita: \((error as NSError).code)"
                    self.recordEvent("Nightscout transport error code \((error as NSError).code); retry at next trigger")
                    self.finishRefresh(false); return
                }
                guard let http = response as? HTTPURLResponse, http.statusCode == 200, let data = data else {
                    let status = (response as? HTTPURLResponse)?.statusCode ?? 0
                    self.nightscoutStatus = "Nightscout HTTP \(status)"
                    self.recordEvent("Nightscout HTTP \(status)")
                    self.finishRefresh(false); return
                }
                do {
                    let items = try JSONDecoder().decode([NightscoutEntry].self, from: data)
                    let readings = items.compactMap { entry -> Reading? in
                        guard let value = entry.sgv, let ms = entry.date, (20...600).contains(value),
                              entry.type != "mbg" else { return nil }
                        let unix = ms < 100_000_000_000 ? ms * 1000 : ms
                        return Reading(value: value, timestampMS: unix, direction: entry.direction ?? "—")
                    }.sorted { $0.timestampMS > $1.timestampMS }
                    guard let fresh = readings.first else {
                        self.nightscoutStatus = "Nessuna lettura CGM valida"
                        self.finishRefresh(false); return
                    }
                    self.recordEvent("CGM timestamp=\(fresh.timestampMS); age=\(Int(fresh.ageSeconds))s")
                    self.latest = fresh
                    self.lastNightscoutSuccess = Date()
                    UserDefaults.standard.set(self.lastNightscoutSuccess, forKey: "last-nightscout-success")
                    self.recordEvent(fresh.fresh ? "Nightscout: risposta valida" : "Nightscout: risposta obsoleta, non inviata")
                    self.nightscoutStatus = fresh.fresh ? "Lettura ricevuta da Nightscout" : "Lettura vecchia: invio bloccato"
                    if self.automatic || self.forceNextFresh {
                        self.sendIfNew(fresh, manual: self.forceNextFresh, checked: true)
                    }
                    self.finishRefresh(true)
                } catch {
                    self.nightscoutStatus = "Risposta Nightscout non decodificabile"
                    self.finishRefresh(false)
                }
            }
        }
        requestTask?.resume()
    }
    func beginScan() {
        if supportsAccessorySetup { authorizeAccessory(); return }
        guard central.state == .poweredOn else { bluetoothStatus = "Accendi il Bluetooth"; return }
        if isConnected { bluetoothStatus = "Haylou RT2 pronto"; return }
        central.stopScan()
        let id = UUID()
        scanID = id
        scanResults = central.retrieveConnectedPeripherals(withServices: [CBUUID(string: WeatherCodec.serviceUUID)])
            .filter { $0.identifier == savedID || Self.matchesRT2($0.name) }
        bluetoothStatus = "Ricerca Haylou RT2..."
        // Nessun filtro service: l'RT2 pubblicizza FEE7, ma espone 001FF dopo connessione.
        central.scanForPeripherals(withServices: nil, options: [CBCentralManagerScanOptionAllowDuplicatesKey: false])
        DispatchQueue.main.asyncAfter(deadline: .now() + 15) { [weak self] in
            guard let self = self, self.scanID == id, self.central.isScanning else { return }
            self.central.stopScan()
            if self.isConnected { self.bluetoothStatus = "Haylou RT2 pronto"; return }
            if self.activePeripheral?.state == .connecting {
                self.bluetoothStatus = "RT2 in attesa di connessione. Puoi riprovare."
            } else if !self.discovering {
                self.bluetoothStatus = self.scanResults.isEmpty ? "Nessun RT2 visibile nella ricerca" : "Seleziona Haylou RT2"
            }
        }
    }
    func connect(_ peripheral: CBPeripheral) {
        central.stopScan()
        if activePeripheral?.identifier != peripheral.identifier { resetGATT() }
        activePeripheral = peripheral
        peripheral.delegate = self
        UserDefaults.standard.set(peripheral.identifier.uuidString, forKey: "rt2-identifier")
        bluetoothStatus = "Connessione a \(peripheral.name ?? "RT2")..."
        guard peripheral.state != .connecting else { return }
        if isConnected, readyHandled { bluetoothStatus = "Haylou RT2 pronto"; return }
        if peripheral.state == .connected {
            discoverOnce(peripheral); return
        }
        writeCharacteristic = nil
        recordEvent("BLE connection requested for authorized peripheral")
        central.connect(peripheral, options: [CBConnectPeripheralOptionNotifyOnDisconnectionKey: true])
    }
    var savedID: UUID? {
        UserDefaults.standard.string(forKey: "rt2-identifier").flatMap(UUID.init(uuidString:))
    }

    private static func matchesRT2(_ name: String?) -> Bool {
        let label = (name ?? "").lowercased()
        return label.contains("rt2") || label.contains("ls10") || label.contains("rt 2")
    }

    func retrySaved() {
        guard let central, central.state == .poweredOn else {
            bluetoothStatus = supportsAccessorySetup ? "Autorizza RT2 con iOS" : "Bluetooth non disponibile"
            return
        }
        central.stopScan()
        retryWork?.cancel(); retryWork = nil
        if let device = activePeripheral, device.identifier == savedID, device.state == .connecting {
            recordEvent("Manual retry of pending RT2 connection")
            bluetoothStatus = "Riprovo la connessione RT2…"
            central.cancelPeripheralConnection(device)
            DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in
                guard let self, device.identifier == self.savedID, device.state == .disconnected else { return }
                self.restoreKnownDevice()
            }
            return
        }
        if isConnected { bluetoothStatus = "Haylou RT2 pronto"; refreshNow(reason: "RT2 pronto"); return }
        restoreKnownDevice()
    }

    private func restoreKnownDevice() {
        guard central != nil, central.state == .poweredOn, let text = UserDefaults.standard.string(forKey: "rt2-identifier"),
              let uuid = UUID(uuidString: text), !isConnected else { return }
        let linked = central.retrieveConnectedPeripherals(withServices: [CBUUID(string: WeatherCodec.serviceUUID), CBUUID(string: "FEE7")])
        let known = central.retrievePeripherals(withIdentifiers: [uuid])
        guard let device = linked.first(where: { $0.identifier == uuid }) ?? known.first(where: { $0.identifier == uuid }) else {
            bluetoothStatus = "RT2 salvato non disponibile. Cerca l’orologio."
            recordEvent("Saved RT2 not retrieved")
            retryConnection()
            return
        }
        if device.state == .disconnecting { retryConnection(); return }
        if device.state == .connecting {
            activePeripheral = device
            device.delegate = self
            bluetoothStatus = "Connessione RT2 in attesa su iOS"
            recordEvent("BLE connection pending with iOS")
            return
        }
        if linked.contains(where: { $0.identifier == uuid }) { recordEvent("Saved RT2 found via system connection") }
        connect(device)
    }
    func verifyAndSend() {
        guard isConnected else { retrySaved(); return }
        guard !forceNextFresh else { return }
        if let lastQueued, Date().timeIntervalSince(lastQueued) < 10 {
            diagnostic = "Invio appena richiesto. Attendi 10 secondi prima di riprovare."
            return
        }
        forceNextFresh = true
        diagnostic = "Verifica Nightscout prima del reinvio…"
        refreshNow(reason: "manual RT2 resend") { [weak self] ok in
            self?.forceNextFresh = false
            if !ok { self?.diagnostic = "Verifica fallita. Nessun reinvio." }
        }
    }

    private func sendIfNew(_ reading: Reading, manual: Bool = false, checked: Bool = false) {
        guard reading.fresh else { diagnostic = "Dato vecchio: invio bloccato (il watch può mostrare un valore precedente)"; return }
        guard let approx = reading.approx else { diagnostic = "Fuori scala: invio bloccato (40–260 mg/dL)"; return }
        let retry = checked && delivery.retryDue(reading.timestampMS, at: Date())
        let repeatLatest = reading.timestampMS == lastQueuedReading && (manual || retry)
        guard repeatLatest || SyncPolicy.shouldSend(timestamp: reading.timestampMS, previous: lastQueuedReading, now: Date()) else {
            if manual { diagnostic = "Nightscout ha restituito una lettura precedente. Reinvio bloccato." }
            return
        }
        guard isConnected, let peripheral = activePeripheral, let characteristic = writeCharacteristic else {
            diagnostic = "RT2 non connesso; nuova lettura non trasmessa"
            recordEvent("BLE deferred: disconnected; latest reading retained")
            return
        }
        do {
            let bytes = try WeatherCodec.build(temperature: approx.celsius, climate: Trend.climate(reading.direction))
            let maxSize = peripheral.maximumWriteValueLength(for: .withoutResponse)
            guard bytes.count <= maxSize else {
                diagnostic = "MTU insufficiente: \(maxSize) byte disponibili, frame \(bytes.count); nessuna scrittura"
                return
            }
            guard peripheral.canSendWriteWithoutResponse else {
                diagnostic = "BLE occupato: non invio, riproverò alla lettura successiva"
                return
            }
            peripheral.writeValue(Data(bytes), for: characteristic, type: .withoutResponse)
            lastQueuedReading = reading.timestampMS
            let requested = Date()
            delivery.requested(reading.timestampMS, at: requested)
            weatherStatus = "Comando 26 inviato all’API. In attesa di risposta RT2."
            if repeatLatest { recordEvent(manual ? "RT2 manual resend" : "RT2 single retry after missing reply") }
            lastQueued = requested
            if liveEnabled { live.sent(at: requested, reading: reading.date) }
            UserDefaults.standard.set(Int(reading.timestampMS), forKey: "last-queued-ms")
            UserDefaults.standard.set(lastQueued, forKey: "last-queued-at")
            diagnostic = "Scrittura BLE richiesta: \(reading.value) mg/dL → \(approx.shownFahrenheit) °F (±\(approx.difference)). Ricezione non confermata."
            recordEvent("BLE: API write requested state=\(UIApplication.shared.applicationState.rawValue); CGM timestamp=\(reading.timestampMS); age=\(Int(reading.ageSeconds))s; display NOT confirmed")
        } catch {
            diagnostic = "Errore encoder: \((error as NSError).code)"
        }
    }
    // MARK: Core Bluetooth
    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        if central.state == .poweredOn {
            bluetoothStatus = "Bluetooth acceso"
            startLiveIfReady()
            if automatic || activePeripheral?.state == .connected { restoreKnownDevice() }
        } else {
            resetGATT()
            bluetoothStatus = "Bluetooth non disponibile (stato \(central.state.rawValue))"
        }
    }
    func centralManager(_ central: CBCentralManager, willRestoreState dict: [String: Any]) {
        let restored = dict[CBCentralManagerRestoredStatePeripheralsKey] as? [CBPeripheral] ?? []
        recordEvent("Core Bluetooth: ripristino sessione (\(restored.count) periferiche)")
        if let device = restored.first(where: { $0.identifier.uuidString == UserDefaults.standard.string(forKey: "rt2-identifier") }) {
            activePeripheral = device
            device.delegate = self
            bluetoothStatus = "Connessione BLE recuperata dal sistema"
            if automatic, device.state == .disconnected { retryConnection(immediate: true) }
            if central.state == .poweredOn, device.state == .connected {
                discoverOnce(device)
            }
        }
    }
    func centralManager(_ central: CBCentralManager, didDiscover peripheral: CBPeripheral,
                        advertisementData: [String: Any], rssi RSSI: NSNumber) {
        let label = (peripheral.name ?? (advertisementData[CBAdvertisementDataLocalNameKey] as? String) ?? "").lowercased()
        guard peripheral.identifier == savedID || Self.matchesRT2(label) ||
              Self.matchesRT2(advertisementData[CBAdvertisementDataLocalNameKey] as? String) else { return }
        if !scanResults.contains(where: { $0.identifier == peripheral.identifier }) {
            scanResults.append(peripheral)
        }
    }
    func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        guard peripheral.identifier.uuidString == UserDefaults.standard.string(forKey: "rt2-identifier") else { return }
        central.stopScan()
        retryWork?.cancel(); retryWork = nil
        resetGATT()
        activePeripheral = peripheral
        peripheral.delegate = self
        bluetoothStatus = "Connesso, identifico servizi..."
        recordEvent("Core Bluetooth: connessione stabilita")
        discoverOnce(peripheral)
    }
    func centralManager(_ central: CBCentralManager, didFailToConnect peripheral: CBPeripheral, error: Error?) {
        guard peripheral.identifier == activePeripheral?.identifier else { return }
        bluetoothStatus = "Connessione non riuscita"
        recordEvent("BLE connection failed; code=\((error as NSError?)?.code ?? 0)"); retryConnection()
    }
    func centralManager(_ central: CBCentralManager, didDisconnectPeripheral peripheral: CBPeripheral,
                        error: Error?) {
        guard peripheral.identifier == activePeripheral?.identifier else { return }
        resetGATT()
        bluetoothStatus = "Disconnesso: \(error?.localizedDescription ?? "nessun errore")"
        diagnostic = "Nessun nuovo invio: il quadrante può mostrare una glicemia obsoleta"
        recordEvent("Core Bluetooth: periferica disconnessa")
        retryConnection(immediate: true)
    }
    func peripheral(_ peripheral: CBPeripheral, didModifyServices invalidatedServices: [CBService]) {
        guard peripheral.identifier == activePeripheral?.identifier else { return }
        recordEvent("BLE GATT services invalidated; rediscover")
        resetGATT(); discoverOnce(peripheral)
    }
    func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
        guard discovering, peripheral.identifier == activePeripheral?.identifier else { return }
        guard error == nil, let services = peripheral.services,
              services.contains(where: { $0.uuid == CBUUID(string: WeatherCodec.serviceUUID) }) else {
            recordEvent("GATT weather service unavailable; retry")
            central.cancelPeripheralConnection(peripheral); retryConnection(); return
        }
        pendingServices = Set(services.map(\.uuid))
        for service in services {
            recordEvent("BLE service discovered \(service.uuid.uuidString)")
            peripheral.discoverCharacteristics(nil, for: service)
        }
    }
    func peripheral(_ peripheral: CBPeripheral, didDiscoverCharacteristicsFor service: CBService, error: Error?) {
        guard peripheral.identifier == activePeripheral?.identifier, pendingServices.remove(service.uuid) != nil else { return }
        let weather = service.uuid == CBUUID(string: WeatherCodec.serviceUUID)
        guard error == nil else {
            recordEvent("GATT discovery failed for \(service.uuid.uuidString)")
            if weather { central.cancelPeripheralConnection(peripheral); retryConnection() }
            return
        }
        for ch in service.characteristics ?? [] {
            recordEvent("BLE characteristic \(ch.uuid.uuidString); properties=\(ch.properties.rawValue)")
            if weather, ch.uuid == CBUUID(string: WeatherCodec.writeUUID), ch.properties.contains(.writeWithoutResponse) {
                writeCharacteristic = ch
            }
            subscribe(peripheral, characteristic: ch)
        }
        if weather, writeCharacteristic != nil, !readyHandled {
            readyHandled = true; discovering = false; reconnectAttempt = 0
            bluetoothStatus = "Haylou RT2 pronto"
            recordEvent("Core Bluetooth: caratteristica meteo pronta")
            if automatic {
                if let pending = latest { sendIfNew(pending) }
                refreshNow(reason: "connessione BLE")
            }
        } else if weather, writeCharacteristic == nil {
            recordEvent("GATT writable weather characteristic missing")
            central.cancelPeripheralConnection(peripheral); retryConnection()
        }
    }
    private func subscribe(_ peripheral: CBPeripheral, characteristic: CBCharacteristic) {
        guard characteristic.properties.contains(.notify) || characteristic.properties.contains(.indicate) else { return }
        let key = "\(characteristic.service?.uuid.uuidString ?? "")/\(characteristic.uuid.uuidString)"
        guard !characteristic.isNotifying, subscriptions.insert(key).inserted else { return }
        peripheral.setNotifyValue(true, for: characteristic)
    }
    func peripheral(_ peripheral: CBPeripheral, didUpdateNotificationStateFor characteristic: CBCharacteristic, error: Error?) {
        guard peripheral.identifier == activePeripheral?.identifier else { return }
        let ok = error == nil && characteristic.isNotifying
        recordEvent("BLE: \(characteristic.uuid.uuidString) notifications=\(ok); error code=\((error as NSError?)?.code ?? 0)")
        guard !ok, peripheral.state == .connected else { return }
        let key = "\(characteristic.service?.uuid.uuidString ?? "")/\(characteristic.uuid.uuidString)"
        let attempt = notificationRetries[key, default: 0]
        guard attempt < 3 else { recordEvent("BLE subscription retry limit reached"); return }
        notificationRetries[key] = attempt + 1
        DispatchQueue.main.asyncAfter(deadline: .now() + SyncPolicy.retryDelay(attempt)) { [weak self, weak peripheral] in
            guard let self = self, let peripheral = peripheral,
                  peripheral.identifier == self.activePeripheral?.identifier,
                  peripheral.state == .connected else { return }
            self.subscriptions.remove(key)
            self.subscribe(peripheral, characteristic: characteristic)
        }
    }
    func peripheral(_ peripheral: CBPeripheral, didUpdateValueFor characteristic: CBCharacteristic, error: Error?) {
        guard peripheral.identifier == activePeripheral?.identifier else { return }
        guard error == nil, let data = characteristic.value else {
            recordEvent("BLE: evento non leggibile")
            return
        }
        let now = Date()
        let uuid = characteristic.uuid.uuidString
        let key = "\(characteristic.service?.uuid.uuidString ?? "")/\(uuid)"
        let state = UIApplication.shared.applicationState
        let events: [WatchEvent]
        // FFE1 is an opaque stream, not a weather frame or proof of display.
        if RefreshPolicy.isSensorStream(uuid: uuid, bytes: data.count) {
            events = [.other]
        } else {
            var stream = eventStreams[key] ?? WatchEventStream()
            events = stream.receive(Array(data), now: now)
            eventStreams[key] = stream
        }
        if characteristic.uuid == CBUUID(string: WeatherCodec.notifyUUID) ||
            characteristic.uuid == CBUUID(string: WeatherCodec.indicateUUID) {
            for event in events {
                if case .weatherResponse = event {
                    delivery.response()
                    weatherStatus = "\(event.label) · display da verificare"
                    recordEvent("\(event.label), display NOT confirmed")
                } else if event == .malformed {
                    recordEvent("RT2 frame non valido su \(uuid)")
                }
            }
        }
        let count = streamSummary.observe(key: key, state: state.rawValue, now: now)
        if count != nil || events.contains(.findPhoneStart) || events.contains(.findPhoneStop) {
            lastReply = "\(uuid) · \(data.count) byte"
            lastBLEEventKind = uuid
            UserDefaults.standard.set(now, forKey: "last-ble-event")
            let kind = events.map(\.label).joined(separator: ",")
            recordEvent("BLE \(uuid) state=\(state.rawValue) packets=\(count ?? 1) bytes=\(data.count) \(kind)")
        }
        lastBLEEvent = now
        let secondsSinceWrite = lastQueued.map { Int(now.timeIntervalSince($0)) } ?? -1
        guard automatic else { return }
        let findPhone = events.contains(.findPhoneStart)
        if findPhone {
            guard RefreshPolicy.findPhoneCheckDue(lastCheck: lastFindPhoneCheck, now: now) else { return }
            lastFindPhoneCheck = now
        } else {
            // Neither complete weather ACKs nor fragments may cause network polling.
            guard events.contains(.other), secondsSinceWrite < 0 || secondsSinceWrite >= 5,
                  RefreshPolicy.bleCheckDue(lastSuccess: lastNightscoutSuccess, lastAttempt: lastNightscoutCheck, now: now) else { return }
        }
        if state == .background { backgroundBLEWakeCount += 1 }
        UserDefaults.standard.set(backgroundBLEWakeCount, forKey: "background-ble-wake-count")
        recordEvent(findPhone ? "Find Phone start: explicit wrist refresh requested" : "Unclassified BLE event: throttled refresh; not proof of spontaneous wake")
        refreshNow(reason: findPhone ? "findPhoneStart" : "BLE \(uuid) state=\(state.rawValue)")
    }
    func peripheralIsReady(toSendWriteWithoutResponse peripheral: CBPeripheral) {
        guard peripheral.identifier == activePeripheral?.identifier else { return }
        if automatic, let pending = latest { sendIfNew(pending) }
    }
}
