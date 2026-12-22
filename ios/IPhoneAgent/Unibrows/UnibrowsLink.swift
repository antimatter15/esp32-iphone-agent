import CoreBluetooth
import UIKit

/// A link owns one FD42 sequence space. Never replay an ambiguous tap or keystroke.
@MainActor final class UnibrowsLink: ObservableObject {
    static let service = CBUUID(string: "0000FD40-CC7A-482A-984A-7F2ED5B3E58F")
    static let command = CBUUID(string: "0000FD41-8E22-4541-9D4C-21EDAE82ED19")
    static let receipt = CBUUID(string: "0000FD42-8E22-4541-9D4C-21EDAE82ED19")
    static let probe = CBUUID(string: "0000FD43-8E22-4541-9D4C-21EDAE82ED19")
    static let info = CBUUID(string: "180A")
    static let version = CBUUID(string: "2A26")
    let peer: CBPeripheral
    let output: CBCharacteristic
    let feedback: CBCharacteristic
    let keyboard: Bool
    let firmware: String
    let packed: Bool
    private var ledger = RelayCommandCompletion()
    private var generation: UInt64 = 0
    private var waiter: CheckedContinuation<Void, Error>?
    private var anchor: Data?
    private var held = false
    private var dirty = true
    private var failed = false
    var lost: () -> Void = {}
    var permits: () -> Bool = { true }

    init(peer: CBPeripheral, output: CBCharacteristic, feedback: CBCharacteristic,
         keyboard: Bool, firmware: String, name: String, last: UInt32) {
        self.peer = peer; self.output = output; self.feedback = feedback
        self.keyboard = keyboard; self.firmware = firmware
        packed = RelayTyping.supportsPacked(firmware, name: name)
        ledger.continueSequence(after: last)
    }

    @Published private(set) var configuring = false
    @Published private(set) var keepOn: Bool?
    private(set) var shortcutName: String?
    var supportsKeepOn: Bool { (RelayFirmware.build(firmware) ?? 0) >= 111 }

    func preparePowerPreference() async throws {
        try await RelayPowerPreference.applyDefault(supported: supportsKeepOn) {
            _ = try await self.readShortcutName()
            guard let current = self.keepOn else {
                throw DeviceError(message: "The relay did not report its power setting.")
            }
            return current
        } disableShortcuts: {
            _ = try await self.exchangeShortcut(nil, policy: true)
        }
    }

    func setKeepOn(_ enabled: Bool) async throws {
        guard supportsKeepOn else { throw DeviceError(message: "Update the relay to change power behavior.") }
        _ = try await exchangeShortcut(nil, policy: enabled)
        RelayPowerPreference.remember(keepOn: enabled)
    }

    private var shortcutReply: CheckedContinuation<Data, Error>?
    private var shortcutTicket = 0

    func readShortcutName() async throws -> String { try await exchangeShortcut(nil) }

    func writeShortcutName(_ name: String) async throws -> String { try await exchangeShortcut(name) }

    func runShortcut() async throws {
        guard keyboard, !configuring, (RelayFirmware.build(firmware) ?? 0) >= 110 else {
            throw DeviceError(message: "Enable the updated keyboard profile to launch a shortcut.")
        }
        try await emit(Data([0x10, supportsKeepOn ? 2 : 1]))
        // Firmware types after acknowledging the request. Keep subsequent edits
        // and launches out of Spotlight until the longest name has finished.
        configuring = true
        defer { configuring = false }
        try await Task.sleep(for: .seconds(7))
    }

    private func exchangeShortcut(_ name: String?, policy: Bool? = nil) async throws -> String {
        guard !failed, !held, waiter == nil, !configuring, peer.state == .connected,
              (RelayFirmware.build(firmware) ?? 0) >= 110 else {
            throw DeviceError(message: "The relay is busy, disconnected or needs a firmware update.")
        }
        configuring = true
        defer { configuring = false }
        if let name {
            for packet in try RelayShortcut.packets(for: name) {
                peer.writeValue(packet, for: output, type: .withResponse)
            }
        }
        if let policy {
            keepOn = nil // A failed verification leaves the switch unknown until Read succeeds.
            peer.writeValue(RelayShortcut.policyPacket(keepOn: policy), for: output, type: .withResponse)
        }
        var reader = RelayShortcut.Reader(includePolicy: supportsKeepOn)
        for _ in 0..<24 {
            try Task.checkCancellation()
            guard !failed else { break }
            shortcutTicket += 1
            let ticket = shortcutTicket
            let response: Data = try await withCheckedThrowingContinuation { continuation in
                shortcutReply = continuation
                peer.writeValue(reader.query, for: output, type: .withResponse)
                peer.readValue(for: feedback)
                Task { [weak self] in
                    try? await Task.sleep(for: .seconds(3))
                    if self?.shortcutTicket == ticket {
                        self?.shortcutError(DeviceError(message: "Shortcut read timed out. Try reading it again."))
                    }
                }
            }
            if let result = try reader.accept(response) {
                shortcutName = result
                keepOn = reader.keepOn
                guard policy == nil || policy == reader.keepOn else {
                    throw DeviceError(message: "The relay did not save the power setting. Try again.")
                }
                guard name == nil || name == result else {
                    throw DeviceError(message: "The relay did not save that name. Read it again and retry.")
                }
                return result
            }
            if response[1] & 1 != 0 { try await Task.sleep(for: .milliseconds(100)) }
        }
        throw DeviceError(message: "Could not verify the shortcut on the relay.")
    }

    func receiveShortcut(_ data: Data) {
        let pending = shortcutReply
        shortcutReply = nil
        pending?.resume(returning: data)
    }

    func shortcutError(_ error: Error) {
        let pending = shortcutReply
        shortcutReply = nil
        pending?.resume(throwing: error)
    }

    func disconnect() {
        shortcutError(DeviceError(message: "Relay disconnected."))
        failed = true
        let pending = waiter
        waiter = nil
        pending?.resume(throwing: DeviceError(message: "Unibrows disconnected or input unconfirmed."))
    }

    func receive(_ reply: RelayCommandCompletion.Reply) {
        guard let result = ledger.receive(reply), let pending = waiter else { return }
        guard result.success else { abort(); return }
        waiter = nil
        pending.resume()
    }

    private func abort() {
        if held && peer.state == .connected {
            peer.writeValue(Data([0x13,0]), for: output, type: .withResponse)
        }
        disconnect()
        lost()
    }

    private func emit(_ bytes: Data, release: Bool = false) async throws {
        let end = now() + 1
        while !peer.canSendWriteWithoutResponse && now() < end && !failed {
            try await Task.sleep(for: .milliseconds(8))
        }
        if !release { try Task.checkCancellation() }
        guard !failed, !configuring, peer.state == .connected, peer.canSendWriteWithoutResponse,
              waiter == nil, release || permits() else {
            if held { abort() }
            throw DeviceError(message: "Unibrows is not ready or screen sharing ended.")
        }
        generation &+= 1
        let ticket = generation
        let duration = bytes.first == 1 && bytes.count == 5 ? Double(bytes[3]) * Double(bytes[4]) / 1000 : 0.25
        guard let packet = ledger.enqueue(bytes, revision: ticket, now: now(), estimatedFinish: now()+duration, protocolVersion: 3) else {
            throw DeviceError(message: "Unsupported Unibrows packet")
        }
        try await withCheckedThrowingContinuation { continuation in
            waiter = continuation
            peer.writeValue(packet, for: output, type: .withoutResponse)
            Task { @MainActor [weak self] in
                try? await Task.sleep(for: .seconds(duration + 0.65))
                guard let self, self.generation == ticket, self.waiter != nil else { return }
                self.peer.readValue(for: self.feedback)
                try? await Task.sleep(for: .seconds(1))
                if self.generation == ticket && self.waiter != nil { self.abort() }
            }
        }
    }

    private func releaseButton() async throws {
        guard held else { return }
        try await Task { @MainActor in
            try await self.emit(Data([0x13,0]), release: true)
            self.held = false
        }.value
    }

    static func key(_ combo: String) -> Data? {
        var parts = combo.lowercased().split(separator: "+").map(String.init)
        guard let key = parts.popLast() else { return nil }
        let mods: [String:UInt8] = ["cmd":8,"command":8,"ctrl":1,"control":1,"shift":2,"opt":4,"option":4,"alt":4]
        let named: [String:UInt8] = ["return":40,"enter":40,"esc":41,"escape":41,"delete":42,"backspace":42,
            "tab":43,"space":44,"home":74,"end":77,"right":79,"left":80,"down":81,"up":82]
        var modifier: UInt8 = 0
        for part in parts { guard let m = mods[part] else { return nil }; modifier |= m }
        guard let usage = named[key] ?? (key.count == 1 ? RelayTyping.encode(key)?.first : nil) else { return nil }
        return Data([11, modifier | (usage >= 128 ? 2 : 0), usage & 127])
    }

    /// Manina uses 15-bit positions. While held, only relative reports move an iOS touch.
    static func travel(from a: CGPoint, to b: CGPoint, size: CGSize) -> Data? {
        let dx = (b.x-a.x)*size.width, dy = (b.y-a.y)*size.height
        let distance = hypot(dx,dy)
        guard distance.isFinite, distance > 0 else { return nil }
        let speed = distance < 95 ? 3.0 : distance < 1600 ? 8.0 : 20.0
        let gain = speed == 3 ? 2.0 : speed == 8 ? 10.0 : 45.0
        let dx8 = Int8((dx/distance*speed).rounded()), dy8 = Int8((dy/distance*speed).rounded())
        let steps = max(1,min(255,Int((distance/gain).rounded())))
        return Data([1,UInt8(bitPattern: dx8),UInt8(bitPattern: dy8),UInt8(steps),UInt8(max(15,min(80,450/steps)))])
    }

    func gesture(_ points: [CGPoint], hold: Bool, still: Double, home: Bool = false, previous: Bool = false) async throws {
        guard let first = points.first, !held, points.count >= 2, points.allSatisfy({ (0...1).contains($0.x) && (0...1).contains($0.y) }),
              let hover = AbsolutePointerCommand.hover(x:first.x,y:first.y,width:1,height:1) else {
            throw DeviceError(message: "Invalid Unibrows gesture")
        }
        let size = UIScreen.main.nativeBounds.size
        let legs = home ? [Data([1,0,236,33,30])] : previous ? [Data([1,0,252,2,10]),Data([1,8,0,24,10])] :
            zip(points,points.dropFirst()).compactMap { Self.travel(from: $0, to: $1, size: size) }
        guard !legs.isEmpty else { throw DeviceError(message:"Empty drag") }
        try await position(hover)
        try await Task.sleep(for: .milliseconds(200))
        do {
            held = true
            try await emit(Data([0x13,1]))
            try await Task.sleep(for: .seconds(0.1 + still))
            dirty = true
            for leg in legs { try await emit(leg) }
            if hold { try await Task.sleep(for: .milliseconds(150)) }
        } catch {
            try? await releaseButton()
            throw error
        }
        try await releaseButton()
    }

    private func position(_ data: Data) async throws {
        if dirty {
            var alternate = data
            alternate[1] ^= 0x40
            try await emit(alternate)
        }
        try await emit(data)
        anchor = data
        dirty = false
    }

    func send(_ command: String) async throws -> String {
        let args = command.split(separator:" ").map(String.init)
        let unsupported = DeviceError(message: "Unsupported Unibrows input: " + (args.first ?? ""))
        guard let op = args.first else { throw unsupported }
        switch op {
        case "pace": return "1"
        case "ping":
            guard peer.state == .connected, !failed else { throw DeviceError(message:"Relay offline") }
            peer.readRSSI()
        case "reset","release": try await releaseButton()
        case "abs":
            guard !held, args.count >= 3, let x = Double(args[1]), let y = Double(args[2]),
                  let hover = AbsolutePointerCommand.hover(x:x,y:y,width:32767,height:32767) else { throw unsupported }
            try await position(hover)
        case "click":
            guard var click = anchor, !held else { throw unsupported }
            if dirty { try await position(click) }
            click[0] = 0x14
            try await emit(click)
        case "press":
            guard anchor != nil, !held, !dirty else { throw unsupported }
            try await Task.sleep(for: .milliseconds(180))
            held = true
            try await emit(Data([0x13,1]))
        case "move","scroll":
            guard args.count >= 3, let x = Int(args[1]), let y = Int(args[2]), !held else { throw unsupported }
            let a = UInt8(bitPattern:Int8(clamping:x)), b = UInt8(bitPattern:Int8(clamping:y))
            try await emit(op == "move" ? Data([1,a,b,1,0]) : Data([3,b,a,1,0]))
            dirty = true
        case "type","key":
            guard keyboard else { throw DeviceError(message:"Switch to AgentRelay2KB in setup to type.") }
            if op == "key" {
                guard args.count == 2, let key = Self.key(args[1]) else { throw unsupported }
                try await emit(key)
            } else {
                guard let codes = RelayTyping.encode(String(command.dropFirst(5))) else { throw unsupported }
                var i = 0
                while i < codes.count {
                    let c = codes[i]
                    if c == 44 && i > 0 && codes[i-1] == 44 { try await Task.sleep(for: .seconds(1.2)) }
                    if !packed || c == 40 || c == 43 {
                        try await emit(Data([11,c >= 128 ? 2 : 0,c & 127]))
                        i += 1
                    } else {
                        var end = i+1
                        while end < min(i+4,codes.count), codes[end] != 40, codes[end] != 43,
                              !(codes[end-1] == 44 && codes[end] == 44) { end += 1 }
                        try await emit(Data([0x18] + codes[i..<end]))
                        i = end
                    }
                }
            }
        default: throw unsupported
        }
        return ""
    }
}
