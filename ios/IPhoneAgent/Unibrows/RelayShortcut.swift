import SwiftUI

/// Both Bluetooth profiles use the same flash record but have different peripheral IDs.
/// Remember the user's opt-in in Manina. Never enable automation on a new device implicitly.
@MainActor enum RelayPowerPreference {
    private static let key = "unibrows.allowAutomaticShortcuts"

    static func remember(keepOn: Bool, defaults: UserDefaults = .standard) {
        defaults.set(!keepOn, forKey: key)
    }

    static func applyDefault(supported: Bool, defaults: UserDefaults = .standard,
                             readKeepOn: () async throws -> Bool,
                             disableShortcuts: () async throws -> Void) async throws {
        guard supported, !defaults.bool(forKey: key) else { return }
        if try await !readKeepOn() { try await disableShortcuts() }
    }
}

enum RelayShortcut {
    static let original = "Toggle AssistiveTouch"
    static func packets(for name: String) throws -> [Data] {
        let bytes = Array(name.utf8)
        guard (1...48).contains(bytes.count), bytes.allSatisfy({ (32...126).contains($0) }),
              bytes.first != 32, bytes.last != 32 else {
            throw DeviceError(message: "Use 1–48 printable US keyboard characters without leading or trailing spaces.")
        }
        return stride(from: 0, to: bytes.count, by: 6).map { i in
            Data([0xf4, 1, UInt8(i), UInt8(bytes.count)] + bytes[i..<min(i+6, bytes.count)])
        }
    }

    static func policyPacket(keepOn: Bool) -> Data { Data([0xf4, 2, keepOn ? 1 : 0]) }

    struct Reader {
        private let includePolicy: Bool
        private(set) var keepOn: Bool?
        init(includePolicy: Bool = false) { self.includePolicy = includePolicy }
        private var bytes = Data()
        private var length: Int?
        var query: Data { Data([0xf4, includePolicy ? 3 : 0, UInt8(bytes.count)]) }
        mutating func accept(_ packet: Data) throws -> String? {
            let p = Array(packet)
            guard p.count == 12, p[0] == 0xf4, (includePolicy ? (p[1] & 0xfc) == 0x80 : p[1] <= 1),
                  Int(p[2]) == bytes.count,
                  (1...48).contains(p[3]), Int(p[3]) > bytes.count,
                  length == nil || length == Int(p[3]) else {
                throw DeviceError(message: "Invalid shortcut readback. Reconnect the relay and try again.")
            }
            if p[1] & 1 != 0 { return nil } // Flash operation in progress. Retry this offset.
            if includePolicy {
                let flag = p[1] & 2 != 0
                guard keepOn == nil || keepOn == flag else {
                    throw DeviceError(message: "The setting changed during readback. Tap Read to refresh.")
                }
                keepOn = flag
            }
            let total = Int(p[3])
            length = total
            bytes.append(contentsOf: p.dropFirst(4).prefix(total - bytes.count))
            guard bytes.count == total else { return nil }
            let name = String(decoding: bytes, as: UTF8.self)
            _ = try RelayShortcut.packets(for: name)
            return name
        }
    }
}

struct ShortcutEditor: View {
    @ObservedObject var relay: UnibrowsLink
    @State private var draft = ""
    @State private var saved: String?
    @State private var message = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if relay.supportsKeepOn {
                Toggle("Automatic AssistiveTouch shortcuts", isOn: Binding(
                    get: { relay.keepOn == false },
                    set: { value in
                        Task {
                            do {
                                try await relay.setKeepOn(!value)
                                message = "Power setting saved and verified."
                            } catch { message = error.localizedDescription }
                        }
                    }))
                    .font(.headline)
                    .disabled(relay.keepOn == nil || relay.configuring)
                    .accessibilityIdentifier("relay-keep-assistivetouch")
                Text(relay.keepOn == false
                     ? "The relay can run startup and shutdown shortcuts, including Fast Stop. Turn this off to leave AssistiveTouch on."
                     : "Off by default. Turn on AssistiveTouch once in iPhone Settings. The relay skips startup and shutdown shortcuts and Fast Stop. You can still run your shortcut manually.")
                    .font(.footnote).foregroundStyle(.secondary)
                Divider()
            }
            Label("Launch shortcut", systemImage: "command").font(.headline)
            Text("Enter the exact name from Shortcuts. The keyboard profile types it into Spotlight using the US keyboard layout. This name also applies when automatic launch is enabled in Unibrows.")
                .font(.footnote).foregroundStyle(.secondary)
            TextField("Shortcut name", text: $draft)
                .textFieldStyle(.roundedBorder)
                .autocorrectionDisabled()
                .textInputAutocapitalization(.never)
                .disabled(relay.configuring)
            HStack {
                Button("Read") { Task { await read() } }
                Button("Save") {
                    Task {
                        do {
                            saved = try await relay.writeShortcutName(draft)
                            message = "Saved and verified on the relay."
                        } catch { message = error.localizedDescription }
                    }
                }.disabled(draft == saved)
                Button("Default") { draft = RelayShortcut.original }
            }
            .buttonStyle(.bordered)
            .disabled(relay.configuring)
            if relay.keyboard {
                Button("Run Saved Shortcut") {
                    Task {
                        do {
                            try await relay.runShortcut()
                            message = "Launch requested. Check the Spotlight result on this phone."
                        } catch { message = error.localizedDescription }
                    }
                }
                .buttonStyle(.bordered)
                .disabled(relay.configuring || draft != saved)
            }
            if !message.isEmpty { Text(verbatim: message).font(.footnote) }
        }
        .task {
            if let cached = relay.shortcutName {
                draft = cached
                saved = cached
            } else {
                await read()
            }
        }
    }

    private func read() async {
        do {
            draft = try await relay.readShortcutName()
            saved = draft
            message = ""
        } catch { message = error.localizedDescription }
    }
}
