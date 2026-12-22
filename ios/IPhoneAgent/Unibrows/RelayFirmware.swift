import CoreBluetooth
import NordicDFU
import SwiftUI

enum RelayFirmware {
    static let url = Bundle.main.url(forResource: "dfu_package", withExtension: "zip")
    static let bundled = url.flatMap { try? Data(contentsOf: $0) }.flatMap(revision)

    static func revision(_ data: Data) -> String? {
        let start = Data("<firmware-revision>".utf8), end = Data("</firmware-revision>".utf8)
        guard let range = data.range(of: start, options: .backwards), data.suffix(end.count) == end,
              range.upperBound < data.count - end.count else { return nil }
        let version = String(decoding: data[range.upperBound..<(data.count-end.count)], as: UTF8.self)
        return AbsolutePointerCommand.isNRF52Firmware(version) ? version : nil
    }

    static func openPackage() throws -> DFUFirmware {
        guard let url, bundled != nil else { throw DeviceError(message: "Missing Nordic firmware package.") }
        let package = try DFUFirmware(urlToZipFile: url)
        guard package.valid, package.parts == 1 else { throw DeviceError(message: "Invalid Nordic firmware package.") }
        return package
    }

    static func build(_ revision: String) -> Int? {
        guard AbsolutePointerCommand.isNRF52Firmware(revision) else { return nil }
        return Int(revision.dropFirst(4).prefix(while: { $0.isNumber }))
    }

    static func legacy(_ revision: String) -> Bool {
        revision.range(of: #"^1\.0\.[0-9]+(-[0-9]{4}-[0-9]{2}-[0-9]{2})?$"#, options: .regularExpression) != nil
    }

    static func canUpdate(_ installed: String, to target: String?) -> Bool {
        guard let target, let newer = build(target) else { return false }
        if legacy(installed) { return true }
        guard let old = build(installed) else { return false }
        return old < newer
    }
}

/// NordicDFU owns its own central during the transfer. Callbacks arrive on the main queue.
@MainActor final class RelayUpdater: NSObject, ObservableObject, @preconcurrency DFUServiceDelegate,
                                        @preconcurrency DFUProgressDelegate {
    @Published private(set) var message = ""
    @Published private(set) var percent = 0
    private var controller: DFUServiceController?
    private weak var board: BoardLink?
    private var expected: String?
    var awaitingVerification: Bool { expected != nil }
    private var restoreIdleTimer = false

    func start(_ app: AppModel) {
        let link = app.board
        guard app.canChangeHardware, let revision = link.relayVersion,
              RelayFirmware.canUpdate(revision, to: RelayFirmware.bundled),
              let target = RelayFirmware.bundled else { return }
        do {
            let firmware = try RelayFirmware.openPackage()
            guard let id = link.beginRelayUpdate() else { return }
            board = link
            expected = target
            percent = 0
            message = "Preparing update…"
            restoreIdleTimer = UIApplication.shared.isIdleTimerDisabled
            UIApplication.shared.isIdleTimerDisabled = true
            let service = DFUServiceInitiator(queue: .main).with(firmware: firmware)
            service.delegate = self
            service.progressDelegate = self
            controller = service.start(targetWithIdentifier: id)
            if controller == nil { finish("Could not start the update.", completed: false) }
        } catch {
            message = "Could not open the firmware package. " + error.localizedDescription
        }
    }

    func cancel() { _ = controller?.abort() }

    func dfuStateDidChange(to state: DFUState) {
        guard board?.updatingRelay == true else { return }
        if state == .completed {
            finish("Transfer complete. Reconnect AgentRelay2 to verify the installed version.", completed: true)
        } else if state == .aborted {
            finish("Update cancelled. Reconnect the relay and check its version.", completed: false)
        } else {
            message = state.description
        }
    }

    func dfuError(_ error: DFUError, didOccurWithMessage message: String) {
        finish("Update failed. " + message, completed: false)
    }

    func dfuProgressDidChange(for part: Int, outOf totalParts: Int, to progress: Int,
                              currentSpeedBytesPerSecond: Double, avgSpeedBytesPerSecond: Double) {
        percent = progress
    }

    private func finish(_ status: String, completed: Bool) {
        guard let board, board.updatingRelay else { return }
        controller = nil
        UIApplication.shared.isIdleTimerDisabled = restoreIdleTimer
        message = status
        if !completed { expected = nil }
        board.endRelayUpdate(completed: completed)
    }

    func reset() {
        guard controller == nil else { return }
        expected = nil
        message = ""
    }

    func connected(_ revision: String) {
        guard let expected else { message = ""; return }
        message = revision == expected ? "Connected relay verified on \(revision)." :
            "Connected relay reports \(revision). Expected \(expected)."
        self.expected = nil
    }
}

struct RelayMaintenance: View {
    @ObservedObject var app: AppModel
    @ObservedObject var board: BoardLink
    @ObservedObject var update: RelayUpdater
    var inSetup = false
    @State private var confirm = false

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if !update.message.isEmpty {
                Text(verbatim: update.message).font(.footnote)
            }
            if board.updatingRelay {
                ProgressView(value: Double(update.percent), total: 100) {
                    Text("Updating firmware · \(update.percent)%")
                }
                if !inSetup { Text("Keep Manina open and the relay nearby. Leave the relay powered on.").font(.footnote) }
                Button("Cancel Update", role: .cancel) { update.cancel() }.buttonStyle(.bordered)
            } else if let revision = board.relayVersion {
                if let target = RelayFirmware.bundled, RelayFirmware.canUpdate(revision, to: target) {
                    if inSetup {
                        Label(board.legacyRelay ? "Update required" : "Firmware update available", systemImage: "arrow.down.circle").font(.headline)
                        Text("Start in pointer mode and leave AssistiveTouch on after shutdown.")
                            .font(.subheadline).foregroundStyle(.secondary)
                    } else {
                        Text("Firmware \(revision) → \(target)").font(.footnote)
                        Text("If the keyboard opens on startup, choose Do nothing under Device → On power up in the original Unibrows app. Then close it and restart the relay.")
                            .font(.footnote).foregroundStyle(.secondary)
                    }
                    Button("Update Firmware") { confirm = true }
                        .buttonStyle(.borderedProminent)
                        .disabled(!app.canChangeHardware || (!board.connected && !board.legacyRelay))
                        .confirmationDialog("Update this Unibrows relay?", isPresented: $confirm, titleVisibility: .visible) {
                            Button("Install \(target)") {
                                if board.relayVersion == revision { update.start(app) }
                            }
                        } message: {
                            Text("Close Unibrows and keep the relay nearby and powered on. It will restart in pointer mode with automatic shortcuts off. Your saved shortcut name stays on the relay. You may need to pair again.")
                        }
                }
                if !inSetup, (RelayFirmware.build(revision) ?? 0) >= 110, let relay = board.relay {
                    ShortcutEditor(relay: relay)
                        .id(ObjectIdentifier(relay))
                        .disabled(!app.canChangeHardware && !relay.configuring)
                } else if revision.hasPrefix("ESP32S3") {
                    Text("Update ESP32-S3 relay firmware over USB.").font(.footnote)
                } else if RelayFirmware.bundled == nil {
                    Text("Bundled firmware unavailable.").font(.footnote)
                }
            }
        }
    }
}
