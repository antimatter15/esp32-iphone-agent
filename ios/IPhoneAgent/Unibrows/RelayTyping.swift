import Foundation

/// US keyboard usages. Bit 7 means Left Shift. Return and Tab always travel
/// separately because they can submit a form or change the focused control.
nonisolated enum RelayTyping {
    static func supportsPacked(_ revision: String?, name: String) -> Bool {
        if name == "AgentRelayKB-S3" { return revision == "ESP32S3 1.5.2 no-sleep" }
        guard name == "AgentRelay2KB", let revision,
              revision.range(of: #"^1\.1\.[0-9]+-[0-9]{4}-[0-9]{2}-[0-9]{2}$"#,
                             options: .regularExpression) != nil,
              let build = Int(revision.dropFirst(4).prefix(while: { $0.isNumber })) else { return false }
        return build >= 109
    }

    // Fail before sending any prefix if the text cannot be represented.
    static func encode(_ text: String) -> [UInt8]? {
        var result = [UInt8]()
        for ch in text {
            guard let (modifier, usage) = charToHIDKeyPress(ch) else { return nil }
            result.append(usage | (modifier == 2 ? 0x80 : 0))
        }
        return result
    }

    /// Poll on the Bluetooth actor. A nil state invalidates the whole run.
    /// No partial or uncertain delivery may fall back to retyping the text.
    @MainActor static func send(_ codes: [UInt8], packed: Bool,
                                poll: () -> (pending: Int, writable: Bool)?,
                                write: (Data) -> Bool) async -> Bool {
        func ready(limit: Int, writing: Bool) async -> Bool {
            let deadline = ContinuousClock.now + .seconds(2)
            while !Task.isCancelled, ContinuousClock.now < deadline {
                guard let state = poll() else { return false }
                if state.pending < limit && (!writing || state.writable) { return true }
                do { try await Task.sleep(for: .milliseconds(2)) } catch { return false }
            }
            return false
        }

        var i = 0
        while i < codes.count {
            let code = codes[i]
            if code == 44 && i > 0 && codes[i - 1] == 44 {
                // iOS can replace two spaces with period-space even with
                // autocorrection off. Start the pause after the first receipt.
                guard await ready(limit: 1, writing: false) else { return false }
                do { try await Task.sleep(for: .milliseconds(1200)) } catch { return false }
            }
            if !packed || code == 40 || code == 43 {
                guard await ready(limit: 1, writing: true),
                      write(Data([11, code & 0x80 == 0 ? 0 : 2, code & 127])) else { return false }
                if packed {
                    guard await ready(limit: 1, writing: false) else { return false }
                }
                do { try await Task.sleep(for: .milliseconds(80)) } catch { return false }
                i += 1
            } else {
                var end = i + 1
                while end < min(i + 4, codes.count), codes[end] != 40, codes[end] != 43,
                      !(codes[end - 1] == 44 && codes[end] == 44) { end += 1 }
                guard await ready(limit: 2, writing: true),
                      write(Data([0x18] + codes[i..<end])) else { return false }
                i = end
            }
        }
        return await ready(limit: 1, writing: false)
    }

    private static func charToHIDKeyPress(_ ch: Character) -> (modifier: UInt8, keycode: UInt8)? {
        let shift: UInt8 = 0x02
        if let ascii = ch.asciiValue {
            if ascii >= 0x61 && ascii <= 0x7A { return (0, ascii - 0x61 + 0x04) }       // a-z
            if ascii >= 0x41 && ascii <= 0x5A { return (shift, ascii - 0x41 + 0x04) }   // A-Z
            if ascii >= 0x31 && ascii <= 0x39 { return (0, ascii - 0x31 + 0x1E) }       // 1-9
        }
        switch ch {
        case "0": return (0, 0x27)
        case " ": return (0, 0x2C)
        case "\n": return (0, 0x28)
        case "\t": return (0, 0x2B)
        case "-": return (0, 0x2D);  case "_": return (shift, 0x2D)
        case "=": return (0, 0x2E);  case "+": return (shift, 0x2E)
        case "[": return (0, 0x2F);  case "{": return (shift, 0x2F)
        case "]": return (0, 0x30);  case "}": return (shift, 0x30)
        case "\\": return (0, 0x31); case "|": return (shift, 0x31)
        case ";": return (0, 0x33);  case ":": return (shift, 0x33)
        case "'": return (0, 0x34);  case "\"": return (shift, 0x34)
        case "`": return (0, 0x35);  case "~": return (shift, 0x35)
        case ",": return (0, 0x36);  case "<": return (shift, 0x36)
        case ".": return (0, 0x37);  case ">": return (shift, 0x37)
        case "/": return (0, 0x38);  case "?": return (shift, 0x38)
        case "!": return (shift, 0x1E)
        case "@": return (shift, 0x1F)
        case "#": return (shift, 0x20)
        case "$": return (shift, 0x21)
        case "%": return (shift, 0x22)
        case "^": return (shift, 0x23)
        case "&": return (shift, 0x24)
        case "*": return (shift, 0x25)
        case "(": return (shift, 0x26)
        case ")": return (shift, 0x27)
        default: return nil
        }
    }
}
