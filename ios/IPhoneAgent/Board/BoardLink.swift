import CoreBluetooth
import Foundation

enum Hardware: String, CaseIterable, Identifiable {
    case unibrows, esp32
    var id: Self { self }
    var title: String { self == .unibrows ? "Unibrows" : "ESP32 Agent" }
    static let key = "selectedHardware"

    // The first dual-protocol build remembered only the peripheral and its advertised name.
    static func restored(saved: String?, paired: Bool, name: String) -> Self {
        if let saved, let hardware = Self(rawValue: saved) { return hardware }
        return paired && !name.hasPrefix("AgentRelay") && name != "Unibrows" ? .esp32 : .unibrows
    }

    /// A peripheral name describes a Bluetooth profile, not the protocol to use.
    var bluetoothName: String { self == .unibrows ? "AgentRelay" : title }

    func pairingHelp(name: String) -> String {
        if self == .unibrows {
            let profile = name.hasPrefix("AgentRelay") ? name : bluetoothName
            return String(localized: "Pairing failed. In Settings › Bluetooth, forget \(profile), then wake your Unibrows relay and scan again.")
        }
        return String(localized: "Pairing failed. Replug the board, then forget \(name.isEmpty ? title : name) in Settings › Bluetooth.")
    }

    @MainActor var service: CBUUID { self == .unibrows ? UnibrowsLink.service : BoardUUID.service }
    @MainActor var discoveryServices: [CBUUID] { self == .unibrows ? [service, UnibrowsLink.info] : [service] }
    @MainActor var scanServices: [CBUUID] { self == .unibrows ? [service, CBUUID(string: "1812")] : [service] }

    @MainActor func accepts(name: String, services: [CBUUID]) -> Bool {
        // Do not guess when an advertisement lists both incompatible control protocols.
        let other: Hardware = self == .unibrows ? .esp32 : .unibrows
        guard !services.contains(other.service) else { return false }
        if services.contains(service) { return true }
        // Some relay profiles advertise only HID. Never claim another nearby mouse or keyboard.
        return self == .unibrows && name.hasPrefix("AgentRelay") && (services.isEmpty || services.contains(CBUUID(string: "1812")))
    }
}

/// A keyboard and its pointer have distinct identities. A UUID in the iOS cache
/// tells us which profile was last used, not which one is awake.
enum RelayReconnect: Equatable {
    case scan, connect, awaitConnection, discover

    static func next(live: CBPeripheralState?, restored: Bool) -> Self {
        guard let live, live != .disconnecting else { return .scan }
        if restored && live == .disconnected { return .scan }
        if restored && live == .connected { return .discover }
        if restored && live == .connecting { return .awaitConnection }
        // A system HID connection still needs a connection from this central.
        return .connect
    }

    static func shouldResume(_ id: UUID, saved: UUID?, choosing: Bool) -> Bool {
        !choosing && id == saved
    }
}

/// CoreBluetooth central for the board: scan, connect (bonding happens on the first `net` read), command
/// writes, status / reply / video notifies. Reconnects on its own; restores state when iOS relaunches the app.
@MainActor final class BoardLink: NSObject, ObservableObject, BoardTransport {
    struct Found: Identifiable, Equatable {
        let id: UUID
        let name: String
        let rssi: Int
    }

    @Published private(set) var hardware: Hardware = .unibrows
    @Published private(set) var state: CBManagerState = .unknown
    @Published private(set) var found: [Found] = []
    @Published private(set) var scanning = false
    private(set) var scanStarted = 0.0  // now() when the last scan began (BoardPick.sole waits for others to show)
    @Published private(set) var connected = false  // subscribed and ready for commands
    @Published private(set) var connecting = false
    @Published private(set) var linking = false    // connected over the air, pairing / subscribing
    @Published private(set) var pairedID: UUID?
    @Published private(set) var name = ""
    @Published private(set) var status: BoardStatus? { didSet { if let status { lastStatus = status } } }
    /// The last status the board sent, kept when `status` is dropped with a wireless board's link: a run that ends
    /// because the board went away still says which firmware and input link it was on (run_end `fw`, `transport`).
    private(set) var lastStatus: BoardStatus?
    @Published private(set) var net: NetConfig?
    @Published private(set) var lastError = ""
    @Published private(set) var pairingLost = false  // iOS and the board disagree about their bond: see forgetBoard
    @Published private(set) var signalStrength: Int?

    let commands = CommandChannel()
    @Published private(set) var relay: UnibrowsLink?
    private var preparingRelay: UnibrowsLink?
    var onRelayStop: () -> Void = {}
    var relayPermitted: () -> Bool = { false }
    let relayUpdater = RelayUpdater()
    @Published private(set) var updatingRelay = false
    @Published private(set) var relayVersion: String?
    var legacyRelay: Bool { relayVersion.map(RelayFirmware.legacy) == true }

    func beginRelayUpdate() -> UUID? {
        guard hardware == .unibrows, connected || legacyRelay, !updatingRelay, !switchPending, relay?.configuring != true,
              let previous = peripheral, previous.state == .connected,
              let version = relayVersion, RelayFirmware.canUpdate(version, to: RelayFirmware.bundled) else { return nil }
        updatingRelay = true
        stopScan()
        retryTask?.cancel()
        connectionDeadline?.cancel()
        peripheral = nil
        previous.delegate = nil
        central.cancelPeripheralConnection(previous)
        setDisconnected()
        found = []
        candidates.removeAll()
        return previous.identifier
    }

    func endRelayUpdate(completed: Bool) {
        updatingRelay = false
        if completed {
            // A keyboard relay reboots as the pointer profile. Legacy relays also change identity.
            forget()
            Task {
                try? await Task.sleep(for: .seconds(2))
                if hardware == .unibrows && !scanning && pairedID == nil { scan() }
            }
        } else {
            reconnect()
        }
    }
    private var relayMode: Bool?
    private var relaySequence: UInt32?
    @Published private(set) var switchPending = false
    private var restoredRelay = false
    private(set) var choosingRelay = false
    var canRescanRelay: Bool {
        hardware == .unibrows && !updatingRelay && !legacyRelay && !connected &&
            state == .poweredOn && (connecting || linking || !scanning || !found.isEmpty)
    }

    func enableRelayKeyboard() {
        guard let relay, !relay.configuring, !relay.keyboard, !relay.firmware.hasPrefix("ESP"), !switchPending else { return }
        switchPending = true
        relay.peer.writeValue(Data([7]), for: relay.output, type: .withResponse)
        Task {
            try? await Task.sleep(for: .seconds(3))
            guard switchPending else { return }
            switchPending = false
            retryDiscovery()
        }
    }

    private func readyRelay(_ p: CBPeripheral) {
        guard linking, preparingRelay == nil, let revision = relayVersion, let last = relaySequence, let kb = relayMode,
              let cmd = chars[UnibrowsLink.command], let feedback = chars[UnibrowsLink.receipt] else { return }
        guard AbsolutePointerCommand.supportsFirmware(revision) else {
            failConnection("Update the relay firmware using Unibrows.", retry: false); return
        }
        let device = UnibrowsLink(peer: p, output: cmd, feedback: feedback, keyboard: kb, firmware: revision, name: name, last: last)
        device.lost = { [weak self] in self?.dropLink() }
        device.permits = { [weak self] in self?.relayPermitted() == true }
        // Keep input and the editor unavailable until the encrypted readback completes.
        preparingRelay = device
        Task { [weak self] in
            do {
                try await device.preparePowerPreference()
            } catch {
                guard let self, preparingRelay === device else { return }
                failConnection("Could not verify the relay’s AssistiveTouch setting. " + error.localizedDescription)
                return
            }
            guard let self, preparingRelay === device, peripheral === p, linking else { return }
            preparingRelay = nil
            finishRelaySetup(device)
        }
    }

    private func finishRelaySetup(_ device: UnibrowsLink) {
        let p = device.peer
        let revision = device.firmware
        relay = device
        connectionDeadline?.cancel()
        stopScan()
        rememberConnection(p.identifier)
        readySince = now()
        linking = false
        connected = true
        pairingLost = false
        lastError = ""
        failures = 0; encryptFailures = 0
        commands.linkUp()
        var state = BoardStatus()
        state.abs = 1; state.hid = "ok"; state.board = "unibrows"; state.name = name
        if let version = revision.split(separator:" ").first(where: { $0.first?.isNumber == true }) {
            state.fw = FirmwareVersion(version.prefix(while: { $0 != "-" }).split(separator:".").compactMap { Int($0) })
        }
        updateStatus(state)
        onLinkUp?()
        relayUpdater.connected(revision)
        log("Unibrows ready: " + name + " " + revision)
    }

    var onVideo: ((Data) -> Void)?
    var onStatus: ((BoardStatus) -> Void)?
    var onLinkUp: (() -> Void)?
    var onLinkDown: (() -> Void)?
    private var lastNotify = 0.0  // last notification of any kind, to tell a supervision timeout from a peer drop
    private var statusRevision = 0
    private var revisionAtDisconnect = 0
    private var wirelessBoardID: UUID?
    private var currentStatus: BoardStatus? { statusRevision == revisionAtDisconnect ? nil : status }
    var needsWirelessPointer: Bool {
        if let currentStatus { return currentStatus.isWirelessHID && (!connected || !currentStatus.inputReady) }
        return wirelessBoardID != nil && pairedID == wirelessBoardID
    }
    private var readySince = 0.0
    var log: (String) -> Void = { print($0) }

    private var central: CBCentralManager!
    private var peripheral: CBPeripheral?
    private var chars: [CBUUID: CBCharacteristic] = [:]
    private var subscribed = Set<CBUUID>()
    private var netWaiters: [CheckedContinuation<NetConfig, Error>] = []
    private static let pairedKey = "pairedBoard"
    private var statusReads: Task<Void, Never>?
    private var scanDeadline: Task<Void, Never>?
    private var connectionDeadline: Task<Void, Never>?
    private var retryTask: Task<Void, Never>?
    private var failures = 0  // connect/setup failures in a row, for the retry back-off
    private var candidates: [UUID: CBPeripheral] = [:]
    /// The name each board advertised last. CBPeripheral.name is iOS's cached copy: after a reflash with another
    /// `--name` the app connected as "ESP32 Agent 6AD5" while the board advertised "Manina02 6AD5" (2026-11-26).
    private var advertised: [UUID: String] = [:]
    let mock: Bool  // demo data: no Bluetooth, every command answers ok (MockMode)

    init(mock: Bool = false) {
        self.mock = mock
        super.init()
        commands.boardStatus = { [weak self] in self?.currentStatus }
        commands.transport = self
        if mock { hardware = .esp32; return }
        pairedID = UserDefaults.standard.string(forKey: Self.pairedKey).flatMap(UUID.init)
        hardware = Self.savedHardware()
        UserDefaults.standard.set(hardware.rawValue, forKey: Hardware.key)
        central = CBCentralManager(delegate: self, queue: .main, options: [
            CBCentralManagerOptionRestoreIdentifierKey: "iphone-agent-central",
            CBCentralManagerOptionShowPowerAlertKey: true,
        ])
    }

    var isConnected: Bool { connected }
    var mtu: Int { peripheral.map { $0.maximumWriteValueLength(for: .withoutResponse) + 3 } ?? 0 }

    // MARK: - scan / pair

    /// Refresh readiness without forgetting pairing or changing streaming/gesture state.
    func refreshStatus() async throws {
        if mock { return }
        guard state == .poweredOn else {
            throw DeviceError(message: String(localized: "Turn on Bluetooth to refresh the board status."))
        }
        if !connected {
            if pairedID != nil { reconnect() }
            else if !scanning { scan() }
            let deadline = now() + 8
            while !connected && now() < deadline && (connecting || linking || scanning) {
                try await Task.sleep(for: .milliseconds(200))
            }
        }
        if let relay, connected { relay.peer.readRSSI(); return }
        guard connected, let peripheral, let characteristic = chars[BoardUUID.status] else {
            let message = !lastError.isEmpty ? lastError : pairedID == nil
                ? String(localized: "Tap Board to choose a device.")
                : String(localized: "Still reconnecting. Keep the board nearby.")
            throw DeviceError(message: message)
        }
        let revision = statusRevision
        peripheral.readValue(for: characteristic)
        peripheral.readRSSI()
        let deadline = now() + 3
        while connected && revision == statusRevision && now() < deadline {
            try await Task.sleep(for: .milliseconds(100))
        }
        guard connected, statusRevision != revision else {
            throw DeviceError(message: String(localized: "No fresh board status received. Try again."))
        }
    }

    private static func savedHardware(in defaults: UserDefaults = .standard) -> Hardware {
        Hardware.restored(saved: defaults.string(forKey: Hardware.key),
                          paired: defaults.string(forKey: pairedKey).flatMap(UUID.init) != nil,
                          name: defaults.string(forKey: BoardName.key) ?? "")
    }

    // The simulated ESP32 is independent of the user's physical hardware choice.
    var pickerSelection: Hardware { mock ? Self.savedHardware() : hardware }

    private func rememberConnection(_ id: UUID) {
        pairedID = id
        UserDefaults.standard.set(id.uuidString, forKey: Self.pairedKey)
        UserDefaults.standard.set(hardware.rawValue, forKey: Hardware.key)
        BoardName.seen(name.isEmpty ? hardware.bluetoothName : name)
    }

    /// Demo sessions have no Bluetooth central. Save the real selection for
    /// the next launch without ever sending commands through a simulated link.
    static let resumeSetupKey = "resumeHardwareSetupAfterDemo"

    func prepareHardwareAfterDemo(_ selection: Hardware, defaults: UserDefaults = .standard) {
        guard mock else { return }
        if Self.savedHardware(in: defaults) != selection {
            defaults.removeObject(forKey: Self.pairedKey)
            defaults.set(selection.bluetoothName, forKey: BoardName.key)
        }
        defaults.set(selection.rawValue, forKey: Hardware.key)
        defaults.set(true, forKey: Self.resumeSetupKey)
        defaults.set(false, forKey: MockMode.key)
    }

    func selectHardware(_ selection: Hardware) {
        guard !mock, !updatingRelay else { return }
        if selection != hardware {
            relayUpdater.reset()
            stopScan()
            switchPending = false
            forget()
            candidates.removeAll()
            advertised.removeAll()
            found = []
            name = ""
            lastError = ""
            pairingLost = false
            failures = 0
            encryptFailures = 0
            BoardName.seen(selection.bluetoothName)
            hardware = selection
        }
        UserDefaults.standard.set(selection.rawValue, forKey: Hardware.key)
    }

    func scan(choosing: Bool = false) {
        guard !updatingRelay, !legacyRelay, state == .poweredOn, !mock, !connected, !connecting, !linking else { return }
        if scanning { stopScan() }
        found = []
        if hardware == .unibrows {
            candidates.removeAll()
            signalStrength = nil
            choosingRelay = choosing
        }
        if !choosing { lastError = "" }
        scanning = true
        scanStarted = now()
        central.scanForPeripherals(withServices: hardware.scanServices, options: nil)
        log("BLE scanning for board service")
        scanDeadline?.cancel()
        scanDeadline = Task { [weak self] in
            guard (try? await Task.sleep(nanoseconds: 12_000_000_000)) != nil, let self, self.scanning else { return }
            self.stopScan()
            if self.found.isEmpty && self.lastError.isEmpty {
                self.lastError = self.hardware == .unibrows
                    ? "No relay found. Wake your relay and tap Scan Again."
                    : String(localized: "No board found. Check its power, keep it nearby, and scan again.")
            }
        }
        // A board already connected by another app may no longer advertise.
        for p in central.retrieveConnectedPeripherals(withServices: [hardware.service]) {
            guard scanning else { break }
            if p.state != .disconnecting { discovered(p, name: p.name ?? hardware.title, rssi: 0) }
        }
    }

    func stopScan() {
        scanDeadline?.cancel()
        // Bluetooth turning off ends the scan. Only stop an active radio scan.
        if let central, central.state == .poweredOn, central.isScanning { central.stopScan() }
        scanning = false
    }

    /// Connect to a board and remember it; reading `net` then triggers the iOS pairing prompt.
    func pair(_ id: UUID) {
        guard !updatingRelay else { return }
        if id != pairedID { status = nil; lastStatus = nil; wirelessBoardID = nil }
        if mock { return mockPair(id) }
        retryTask?.cancel()
        if hardware == .unibrows {
            guard !connecting, !linking, !connected, candidates[id] != nil else { return }
            pairingLost = false
            choosingRelay = false
        }
        stopScan()
        pairedID = id
        lastError = ""
        if let previous = peripheral, previous.identifier != id {
            peripheral = nil
            central.cancelPeripheralConnection(previous)
            setDisconnected()
        }
        peripheral = candidates[id]
        reconnect()
    }

    /// Ask the board to erase its bonds, then forget it here. iOS keeps its own bond: the user removes
    /// "ESP32 Agent" in Settings > Bluetooth (apps cannot do that).
    func unpair() async {
        _ = try? await commands.send("unpair")
        forget()
    }

    /// Forget the board in the app only.
    func forget() {
        retryTask?.cancel()
        connectionDeadline?.cancel()
        let previous = peripheral
        peripheral = nil
        if let previous, central?.state == .poweredOn { central?.cancelPeripheralConnection(previous) }
        pairedID = nil
        if hardware == .unibrows {
            found = []
            candidates.removeAll()
            choosingRelay = false
            restoredRelay = false
        }
        status = nil
        lastStatus = nil
        wirelessBoardID = nil
        signalStrength = nil
        if !mock { UserDefaults.standard.removeObject(forKey: Self.pairedKey) }
        setDisconnected()
    }

    func retryDiscovery() {
        forget()
        lastError = ""
        scan()
    }

    /// Cancel a pending profile without deleting either the iOS bond or the
    /// saved choice. Only a successful connection replaces the saved UUID.
    func rescanRelay() {
        guard canRescanRelay else { return }
        lastError = ""
        pairingLost = false
        recoverRelay()
    }

    private func recoverRelay() {
        retryTask?.cancel()
        let previous = peripheral
        peripheral = nil
        restoredRelay = false
        setDisconnected()
        if let previous { central.cancelPeripheralConnection(previous) }
        scan(choosing: true)
    }

    private func discovered(_ p: CBPeripheral, name: String, rssi: Int) {
        candidates[p.identifier] = p
        if rssi < 0, p.identifier == pairedID { signalStrength = rssi }  // another board's signal is not ours
        let item = Found(id: p.identifier, name: name, rssi: rssi)
        if let i = found.firstIndex(where: { $0.id == item.id }) { found[i] = item } else { found.append(item) }
        log("BLE found \(name), RSSI \(rssi)")
        // Developer launch flag (devicectl ... -pair-first): pair the first board found, no taps needed.
        if !choosingRelay && pairedID == nil && ProcessInfo.processInfo.arguments.contains("-pair-first") { return pair(p.identifier) }
        if RelayReconnect.shouldResume(p.identifier, saved: pairedID, choosing: choosingRelay),
           !connected && !linking && !connecting {
            stopScan()
            peripheral = p
            reconnect()
        }
    }

    /// A failed connect or setup. A paired board is tried again (a timeout or failed encryption is often a busy
    /// radio, e.g. right as Screen Mirroring starts: 2026-10-19), backing off to 30 s; firmware problems are not.
    private var encryptFailures = 0

    /// The board takes new phones only in the 3 minutes after power-on (ble_link.cpp PAIR_WINDOW_MS); outside them
    /// it drops a new bond, and iOS then keeps a bond the board no longer has. Fix: replug the board, forget it on
    /// the phone, pair again. Apps cannot forget a bond themselves.
    private var forgetBoard: String { hardware.pairingHelp(name: name) }

    /// iOS says "Peer removed pairing information" when the board was reflashed or refused a new bond.
    private func describe(_ error: Error?) -> String {
        if (error as? CBError)?.code == .peerRemovedPairingInformation { pairingLost = true; return forgetBoard }
        return error?.localizedDescription ?? "connect failed"
    }

    private func failConnection(_ message: String, retry: Bool = true) {
        retryTask?.cancel()
        // The board no longer knows this phone's pairing keys (e.g. it was reflashed or paired with other
        // devices): iOS keeps failing to encrypt until the phone forgets the board, so say how.
        encryptFailures = message.localizedCaseInsensitiveContains("encrypt") ? encryptFailures + 1 : 0
        if encryptFailures >= 2 { pairingLost = true }
        lastError = pairingLost ? forgetBoard : message
        log("BLE setup failed: \(message)")
        if hardware == .unibrows && retry {
            // A timeout should offer live profiles instead of cycling a cached ID.
            recoverRelay()
            return
        }
        let previous = peripheral
        peripheral = nil
        setDisconnected()
        stopScan()
        if let previous { central.cancelPeripheralConnection(previous) }
        guard retry, pairedID != nil else { return }
        failures += 1
        let delay = min(30, 3 * Double(failures))
        retryTask = Task { [weak self] in
            guard (try? await Task.sleep(nanoseconds: UInt64(delay * 1e9))) != nil else { return }
            self?.reconnect()
        }
    }

    private func reconnect() {
        guard !updatingRelay, !legacyRelay, state == .poweredOn, !mock, !connected, !connecting, !linking, let id = pairedID else { return }
        let action: RelayReconnect
        if hardware == .unibrows {
            let live = peripheral?.identifier == id ? peripheral?.state : nil
            action = RelayReconnect.next(live: live, restored: restoredRelay)
            restoredRelay = false
            if action == .scan {
                peripheral = nil
                if !scanning { scan(choosing: choosingRelay) }
                return
            }
        } else {
            if peripheral?.identifier != id {
                peripheral = central.retrievePeripherals(withIdentifiers: [id]).first
            }
            action = peripheral?.state == .connected ? .discover : .connect
        }
        guard let peripheral else {  // iOS does not know it (yet): find it by scanning, then connect
            lastError = "board not found; scanning"
            if !scanning { scan() }
            return
        }
        peripheral.delegate = self
        name = advertised[peripheral.identifier] ?? peripheral.name ?? name
        connecting = true
        lastError = ""
        log("BLE connecting to \(name)")
        if action == .discover {
            beginDiscovery(peripheral)
        } else {
            armDeadline(seconds: hardware == .unibrows ? 7 : 30)
            if action == .connect { central.connect(peripheral, options: nil) }
        }
    }

    private func armDeadline(seconds: Int) {
        connectionDeadline?.cancel()
        connectionDeadline = Task { [weak self] in
            guard (try? await Task.sleep(for: .seconds(seconds))) != nil, let self, !connected else { return }
            if hardware == .unibrows {
                let stage = connecting ? "Connection" : "Pairing"
                failConnection("\(stage) with \(name) timed out. Wake the relay and select its active profile.")
            } else {
                failConnection(String(localized: "Connection timed out. Keep the board nearby and try again."))
            }
        }
    }

    private func beginDiscovery(_ p: CBPeripheral) {
        connecting = false
        linking = true
        armDeadline(seconds: 30)
        log("board connected, discovering")
        p.discoverServices(hardware.discoveryServices)
    }

    // MARK: - net

    /// Read the network config (the first read pairs the phone with the board). `fresh`: read it again, e.g. for
    /// the board's address: read while it was still joining Wi-Fi after power-on it stays empty (2026-11-06).
    func readNet(fresh: Bool = false) async throws -> NetConfig {
        if !fresh, connected, let net { return net }
        guard let peripheral, let c = chars[BoardUUID.net] else { throw DeviceError(message: "board not connected") }
        return try await withCheckedThrowingContinuation { cont in
            netWaiters.append(cont)
            peripheral.readValue(for: c)
        }
    }

    func writeNet(_ config: NetConfig) throws {
        guard let peripheral, let c = chars[BoardUUID.net] else { throw DeviceError(message: "board not connected") }
        peripheral.writeValue(try JSONEncoder().encode(config), for: c, type: .withResponse)
    }

    // MARK: - BoardTransport

    func write(_ line: String) throws {
        if mock, connected { return mockReply(line) }
        guard let peripheral, let c = chars[BoardUUID.cmd], connected else {
            throw DeviceError(message: "board not connected")
        }
        let data = Data(line.utf8)
        let fast = data.count <= peripheral.maximumWriteValueLength(for: .withoutResponse)
            && c.properties.contains(.writeWithoutResponse) && peripheral.canSendWriteWithoutResponse
        peripheral.writeValue(data, for: c, type: fast ? .withoutResponse : .withResponse)  // long writes need a response
    }

    var maxWrite: Int { peripheral?.maximumWriteValueLength(for: .withoutResponse) ?? 20 }

    func writeIfIdle(_ line: String) -> Bool {
        guard !mock, let peripheral, let c = chars[BoardUUID.cmd], connected,
              c.properties.contains(.writeWithoutResponse), peripheral.canSendWriteWithoutResponse else { return false }
        let data = Data(line.utf8)
        guard data.count <= peripheral.maximumWriteValueLength(for: .withoutResponse) else { return false }
        peripheral.writeValue(data, for: c, type: .withoutResponse)
        return true
    }

    func dropLink() {
        guard let peripheral, !mock else { return }
        central.cancelPeripheralConnection(peripheral)  // didDisconnect reconnects
    }

    // MARK: - demo data

    /// Demo onboarding: Bluetooth is on and one board is nearby, not paired yet.
    func mockFound() {
        state = .poweredOn
        pairedID = nil
        found = [Found(id: UUID(), name: "\(AppName.current) 7C3E", rssi: -58)]
    }

    private func mockPair(_ id: UUID) {
        scanning = true
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 1_200_000_000)
            scanning = false
            mockConnect(name: "\(AppName.current) 7C3E",
                        net: NetConfig(mode: "ap", ssid: "ESP32Agent-7C3E", pass: "demo-pass", ip: "192.168.4.1"))
        }
    }

    /// Pretend a board is paired and connected (MockMode).
    func mockConnect(name: String, net: NetConfig) {
        state = .poweredOn
        self.name = name
        self.net = net
        pairedID = pairedID ?? UUID()
        found = [Found(id: UUID(), name: "\(AppName.current) 7C3E", rssi: -71)]
        status = currentStatus
        connected = true
        commands.linkUp()
        onLinkUp?()
    }

    func updateStatus(_ s: BoardStatus) {
        let merged = (currentStatus?.merged(with: s) ?? s).seen(by: DeviceInfo.model)
        // Either transport: the pointer the app tracked is gone (Bluetooth dropped, USB unplugged or asleep), so
        // in-flight moves and the known position no longer hold.
        if status?.inputReady == true && !merged.inputReady { commands.inputLinkLost() }
        wirelessBoardID = merged.isWirelessHID ? (peripheral?.identifier ?? pairedID) : nil
        // The board's own name beats both iOS's cache and an advertisement seen before a restart.
        if let board = merged.name, !board.isEmpty, board != name {
            log("board name: \(board) (was \(name.isEmpty ? "–" : name))")
            name = board
            if connected && !mock { BoardName.seen(board) }
            if let id = peripheral?.identifier { advertised[id] = board }
        }
        statusRevision += 1
        status = merged
        onStatus?(merged)
        commands.flushUI()  // StopWatchUI: nothing for other boards
    }

    private func mockReply(_ line: String) {
        let parts = line.split(separator: " ").map(String.init)
        let extra = parts.count > 1 && parts[1] == "bench" ? " 6400" : ""
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 40_000_000)
            commands.handleReply("\(parts[0]) ok" + extra)
        }
    }

    /// Notifies may be shortened on a small MTU; read the full status every 5 s and merge it. The board notifies
    /// its status every second, so 5 s of silence (while this loop kept running) means it was unplugged: drop the
    /// link now instead of waiting for the Bluetooth timeout; the pending connect picks it up when it is back.
    private func startFullStatusReads() {
        statusReads?.cancel()
        statusReads = Task { [weak self] in
            var tick = 0, lastTick = now()
            while !Task.isCancelled {
                guard let self, self.connected, let p = self.peripheral, let c = self.chars[BoardUUID.status] else { return }
                if tick % 5 == 0 { p.readValue(for: c); p.readRSSI() }
                if now() - lastTick < 2 && now() - self.lastNotify > 5 {
                    DebugLog.write(String(format: "BLE: no notification for %.0f s; dropping the link", now() - self.lastNotify))
                    return self.dropLink()
                }
                tick += 1
                lastTick = now()
                try? await Task.sleep(nanoseconds: 1_000_000_000)
            }
        }
    }

    func setDisconnected() {
        statusReads?.cancel()
        connectionDeadline?.cancel()
        connecting = false
        net = nil
        revisionAtDisconnect = statusRevision
        if status?.isWirelessHID == true { status = nil }
        let was = connected
        connected = false
        linking = false
        preparingRelay?.disconnect()
        preparingRelay = nil
        relay?.disconnect()
        relay = nil; relayVersion = nil; relayMode = nil; relaySequence = nil
        chars = [:]
        subscribed = []
        commands.linkDown()
        netWaiters.forEach { $0.resume(throwing: DeviceError(message: "board disconnected")) }
        netWaiters = []
        if was {
            log("board disconnected")
            onLinkDown?()
        }
    }
}

extension BoardLink: CBCentralManagerDelegate {
    nonisolated func centralManagerDidUpdateState(_ central: CBCentralManager) {
        MainActor.assumeIsolated {
            state = central.state
            log("BLE state \(central.state.rawValue)")
            if central.state == .poweredOn {
                if pairedID == nil && ProcessInfo.processInfo.arguments.contains("-pair-first") { scan() } else { reconnect() }
            } else {
                stopScan()
                if hardware == .unibrows && central.state != .unknown {
                    peripheral = nil
                    restoredRelay = false
                }
                setDisconnected()
            }
        }
    }

    nonisolated func centralManager(_ central: CBCentralManager, willRestoreState dict: [String: Any]) {
        MainActor.assumeIsolated {
            if let restored = (dict[CBCentralManagerRestoredStatePeripheralsKey] as? [CBPeripheral])?.first(where: { $0.identifier == pairedID }) {
                peripheral = restored
                restoredRelay = hardware == .unibrows
                restored.delegate = self
                log("restored board link after relaunch")
            }
        }
    }

    nonisolated func centralManager(_ central: CBCentralManager, didDiscover p: CBPeripheral,
                                    advertisementData: [String: Any], rssi: NSNumber) {
        MainActor.assumeIsolated {
            let local = advertisementData[CBAdvertisementDataLocalNameKey] as? String
            let name = local ?? advertised[p.identifier] ?? p.name ?? hardware.title
            let services = advertisementData[CBAdvertisementDataServiceUUIDsKey] as? [CBUUID] ?? []
            guard scanning, p.state != .disconnecting, hardware.accepts(name: name, services: services) else { return }
            if let local { advertised[p.identifier] = local }
            discovered(p, name: name, rssi: rssi.intValue)
        }
    }

    nonisolated func centralManager(_ central: CBCentralManager, didConnect p: CBPeripheral) {
        MainActor.assumeIsolated {
            guard p === peripheral else { return }
            guard !linking, !connected else { return }
            name = advertised[p.identifier] ?? p.name ?? name
            beginDiscovery(p)
        }
    }

    nonisolated func centralManager(_ central: CBCentralManager, didFailToConnect p: CBPeripheral, error: Error?) {
        MainActor.assumeIsolated {
            guard p === peripheral else { return }
            lastError = describe(error)
            let e = error as NSError?
            DebugLog.write("BLE connect failed: \(e?.domain ?? "-") \(e?.code ?? 0): \(lastError)")
            failConnection(lastError)
        }
    }

    nonisolated func centralManager(_ central: CBCentralManager, didDisconnectPeripheral p: CBPeripheral,
                                    error: Error?) {
        MainActor.assumeIsolated {
            guard p === peripheral else { return }
            let e = error as NSError?
            DebugLog.write(String(format: "BLE disconnect: %@ %d: %@; last notification %.1f s ago; link up %.0f s",
                                  e?.domain ?? "no error", e?.code ?? 0, e?.localizedDescription ?? "-",
                                  lastNotify > 0 ? now() - lastNotify : -1, readySince > 0 ? now() - readySince : -1))
            // Dropped while pairing (before the encrypted read): the board refused this phone, outside its window.
            if hardware == .unibrows {
                if (connecting || linking) && !switchPending {
                    failConnection(error.map { describe($0) } ?? "Relay disconnected during setup. Choose the active profile.")
                    return
                }
                // The next wake may use a different Bluetooth address.
                peripheral = nil
            } else if linking && (error as? CBError)?.code == .peripheralDisconnected { pairingLost = true }
            setDisconnected()
            if switchPending {
                switchPending = false
                forget()
                Task { try? await Task.sleep(for: .milliseconds(600)); self.scan() }
                return
            }
            if let error { lastError = pairingLost ? forgetBoard : describe(error) }
            retryTask?.cancel()
            retryTask = Task { [weak self] in
                guard (try? await Task.sleep(nanoseconds: 2_000_000_000)) != nil else { return }
                self?.reconnect()
            }
        }
    }
}

extension BoardLink: CBPeripheralDelegate {
    nonisolated func peripheral(_ p: CBPeripheral, didReadRSSI RSSI: NSNumber, error: Error?) {
        MainActor.assumeIsolated {
            guard p === peripheral, error == nil else { return }
            signalStrength = RSSI.intValue
            log("BLE signal \(RSSI.intValue) dBm")
        }
    }

    nonisolated func peripheral(_ p: CBPeripheral, didDiscoverServices error: Error?) {
        MainActor.assumeIsolated {
            guard p === peripheral else { return }
            if let error { failConnection(error.localizedDescription); return }
            guard let service = p.services?.first(where: { $0.uuid == hardware.service }) else {
                failConnection("Expected \(hardware.title). Check the device type and firmware.", retry: false)
                return
            }
            if hardware == .unibrows {
                guard let info = p.services?.first(where: { $0.uuid == UnibrowsLink.info }) else {
                    failConnection("Missing Unibrows firmware information.",retry:false); return
                }
                p.discoverCharacteristics([UnibrowsLink.version],for:info)
                return
            }
            p.discoverCharacteristics(BoardUUID.all, for: service)
        }
    }

    nonisolated func peripheral(_ p: CBPeripheral, didDiscoverCharacteristicsFor service: CBService, error: Error?) {
        MainActor.assumeIsolated {
            guard p === peripheral else { return }
            if let error { failConnection(error.localizedDescription); return }
            let available = Set((service.characteristics ?? []).map(\.uuid))
            if service.uuid == UnibrowsLink.info {
                guard let rev = service.characteristics?.first(where: { $0.uuid == UnibrowsLink.version }) else {
                    failConnection("No relay version",retry:false); return
                }
                p.readValue(for: rev)
                return
            }
            if service.uuid == UnibrowsLink.service {
                for item in service.characteristics ?? [] { chars[item.uuid] = item }
                guard let feedback = chars[UnibrowsLink.receipt], chars[UnibrowsLink.command] != nil else {
                    failConnection("Unibrows needs v3 firmware.",retry:false); return
                }
                p.setNotifyValue(true,for:feedback)
                return
            }
            guard available.isSuperset(of: BoardUUID.all) else {
                failConnection(String(localized: "Board firmware is missing required features. Update the firmware."), retry: false); return
            }
            for c in service.characteristics ?? [] {
                chars[c.uuid] = c
                if [BoardUUID.reply, BoardUUID.status, BoardUUID.video].contains(c.uuid) { p.setNotifyValue(true, for: c) }
            }
        }
    }

    nonisolated func peripheral(_ p: CBPeripheral, didUpdateNotificationStateFor c: CBCharacteristic, error: Error?) {
        MainActor.assumeIsolated {
            guard p === peripheral else { return }
            if let error { failConnection("subscribe \(c.uuid): \(error.localizedDescription)"); return }
            guard c.isNotifying else { return }
            subscribed.insert(c.uuid)
            if c.uuid == UnibrowsLink.receipt {
                if let probe = chars[UnibrowsLink.probe] { p.readValue(for:probe) }
                else if name.hasSuffix("-S3") { relayMode = name == "AgentRelayKB-S3" }
                else { failConnection("Missing encrypted pairing probe.",retry:false); return }
                p.readValue(for:c)
                return
            }
            if !connected && subscribed.isSuperset(of: [BoardUUID.reply, BoardUUID.status, BoardUUID.video]) {
                // Reading the encrypted characteristic triggers pairing before setup is marked ready.
                if let netChar = chars[BoardUUID.net] { p.readValue(for: netChar) }
            }
        }
    }

    nonisolated func peripheral(_ p: CBPeripheral, didWriteValueFor c: CBCharacteristic, error: Error?) {
        MainActor.assumeIsolated {
            if p === peripheral, c.uuid == UnibrowsLink.command, let error { (preparingRelay ?? relay)?.shortcutError(error) }
        }
    }

    nonisolated func peripheral(_ p: CBPeripheral, didUpdateValueFor c: CBCharacteristic, error: Error?) {
        MainActor.assumeIsolated {
            guard p === peripheral else { return }
            lastNotify = now()
            if [UnibrowsLink.probe,UnibrowsLink.receipt,UnibrowsLink.version].contains(c.uuid) {
                guard error == nil, let value = c.value else {
                    failConnection(error?.localizedDescription ?? "Relay read failed"); return
                }
                if c.uuid == UnibrowsLink.version {
                    let version = String(decoding: value, as: UTF8.self).trimmingCharacters(in: .controlCharacters)
                    guard !name.hasSuffix("-S3") || version.hasPrefix("ESP32S3") else {
                        failConnection("Relay hardware and firmware do not match.", retry: false)
                        return
                    }
                    relayVersion = version
                    if legacyRelay {
                        relayUpdater.connected(version)
                        // 1.0 predates FD42 v3 and FD43. Allow DFU without enabling input.
                        connectionDeadline?.cancel()
                        linking = false
                        lastError = "Update this relay to enable pointer control."
                        return
                    }
                    guard let service = p.services?.first(where: { $0.uuid == UnibrowsLink.service }) else { return }
                    p.discoverCharacteristics([UnibrowsLink.command, UnibrowsLink.receipt, UnibrowsLink.probe], for: service)
                    return
                } else if c.uuid == UnibrowsLink.receipt && value.first == 0xf4 {
                    (preparingRelay ?? relay)?.receiveShortcut(value)
                    return
                } else if c.uuid == UnibrowsLink.probe { relayMode = value.first == 1 }
                else if value.count == 6 && value.starts(with:[0xf3,4]), let relay = relay ?? preparingRelay {
                    p.writeValue(Data([0xf3,5]) + value.suffix(4),for:relay.output,type:.withResponse)
                    onRelayStop()
                    Task {
                        try? await Task.sleep(for: .milliseconds(400))
                        if self.relay === relay || self.preparingRelay === relay { p.writeValue(Data([8]),for:relay.output,type:.withResponse) }
                    }
                    return
                } else if let reply = RelayCommandCompletion.Reply(value), reply.protocolVersion == 3 {
                    if let relay { relay.receive(reply); return }
                    relaySequence = reply.sequence
                } else if linking && c.uuid == UnibrowsLink.receipt {
                    if value.first == 0xf3 { p.readValue(for:c); return }
                    failConnection("Unibrows requires command protocol v3.",retry:false); return
                }
                readyRelay(p)
                return
            }
            if c.uuid == BoardUUID.net {
                let waiters = netWaiters
                netWaiters = []
                if let error {
                    waiters.forEach { $0.resume(throwing: error) }
                    if linking { failConnection(error.localizedDescription) }
                } else if let v = c.value, let config = try? JSONDecoder().decode(NetConfig.self, from: v) {
                    net = config
                    if linking && subscribed.isSuperset(of: [BoardUUID.reply, BoardUUID.status, BoardUUID.video]) {
                        connectionDeadline?.cancel()
                        stopScan()
                        // Keep offline diagnostics until reconnect; a status may already have arrived during pairing.
                        status = currentStatus
                        connected = true
                        linking = false
                        lastError = ""
                        pairingLost = false
                        rememberConnection(p.identifier)
                        readySince = now()
                        commands.linkUp()
                        startFullStatusReads()
                        onLinkUp?()
                        log("board ready, encrypted configuration read (MTU \(mtu))")
                        failures = 0; encryptFailures = 0
                    }
                    waiters.forEach { $0.resume(returning: config) }
                } else {
                    waiters.forEach { $0.resume(throwing: DeviceError(message: "bad net config")) }
                }
                return
            }
            guard error == nil, let v = c.value else { return }
            switch c.uuid {
            case BoardUUID.video: onVideo?(v)
            case BoardUUID.reply: commands.handleReply(String(decoding: v, as: UTF8.self))
            case BoardUUID.status:
                if let s = BoardStatus.decode(v) { updateStatus(s) }
            default: break
            }
        }
    }
}

/// The name the board shows in Screen Mirroring and Bluetooth, without its " 1A2B" suffix. Texts that point at it
/// use the board last seen (kept across launches): firmware builds can carry different names. Before any board
/// was seen it is the app's own name, which a board on this build's firmware carries too.
enum BoardName {
    static let key = "boardFamilyName"
    /// Older builds shared a last-seen name across protocols, including devices only seen during a scan.
    nonisolated static var current: String {
        let defaults = UserDefaults.standard
        return displayName(saved: defaults.string(forKey: key), selection: defaults.string(forKey: Hardware.key))
    }

    nonisolated static func displayName(saved: String?, selection: String?) -> String {
        if selection == "unibrows" {
            if let saved, saved.hasPrefix("AgentRelay") { return saved }
            return "AgentRelay"
        }
        if selection == "esp32", saved?.hasPrefix("AgentRelay") == true || saved == "Unibrows" { return "ESP32 Agent" }
        return saved ?? "ESP32 Agent"
    }

    /// "ESP32 Agent 7C3E" → "ESP32 Agent"; a name without the suffix is kept whole.
    nonisolated static func family(_ name: String) -> String? {
        let parts = name.split(separator: " ")
        let suffixed = parts.count > 1 && parts.last!.count == 4 && parts.last!.allSatisfy(\.isHexDigit)
        let family = (suffixed ? parts.dropLast() : parts[...]).joined(separator: " ")
        return family.isEmpty ? nil : family
    }

    nonisolated static func seen(_ name: String) {
        guard let family = family(name), family != UserDefaults.standard.string(forKey: key) else { return }
        UserDefaults.standard.set(family, forKey: key)
    }
}

/// Which board to pair when several are nearby. Boards show up one by one as the scan hears them, and one already
/// connected to this iPhone (as its keyboard, from an earlier pairing) is listed the moment the scan starts: pairing
/// "the only one found" at once paired whichever came first, not necessarily the one the user meant.
enum BoardPick {
    /// Seconds a scan listens before a lone board counts as the only one nearby.
    static let settle = 4.0

    /// Nearest first (strongest signal); a board whose signal is not known yet (0) last.
    static func ordered(_ found: [BoardLink.Found]) -> [BoardLink.Found] {
        found.enumerated().sorted { a, b in
            let (x, y) = (a.element.rssi < 0 ? a.element.rssi : Int.min, b.element.rssi < 0 ? b.element.rssi : Int.min)
            return x != y ? x > y : a.offset < b.offset
        }.map(\.element)
    }

    /// The board to pair without asking: the only one found once the scan has listened `settle` seconds. nil while
    /// others may still show up, and when there are several (the user picks one by name).
    static func sole(_ found: [BoardLink.Found], scanAge: Double) -> BoardLink.Found? {
        found.count == 1 && scanAge >= settle ? found.first : nil
    }
}
