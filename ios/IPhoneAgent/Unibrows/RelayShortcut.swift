import SwiftUI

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

    struct Reader {
        private var bytes = Data()
        private var length: Int?
        var query: Data { Data([0xf4, 0, UInt8(bytes.count)]) }
        mutating func accept(_ packet: Data) throws -> String? {
            let p = Array(packet)
            guard p.count == 12, p[0] == 0xf4, p[1] <= 1, Int(p[2]) == bytes.count,
                  (1...48).contains(p[3]), Int(p[3]) > bytes.count,
                  length == nil || length == Int(p[3]) else {
                throw DeviceError(message: "Invalid shortcut readback. Reconnect the relay and try again.")
            }
            if p[1] == 1 { return nil } // Flash operation in progress. Retry this offset.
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
            Label("Launch shortcut", systemImage: "command").font(.headline)
            Text("Enter the exact name from Shortcuts. The keyboard profile types it into Spotlight using the US keyboard layout. This also changes the original Unibrows app’s power-up launch. Stop still uses Toggle AssistiveTouch.")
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
        .task { await read() }
    }

    private func read() async {
        do {
            draft = try await relay.readShortcutName()
            saved = draft
            message = ""
        } catch { message = error.localizedDescription }
    }
}
