import XCTest
import CoreBluetooth
@testable import IPhoneAgent

@MainActor final class UnibrowsTests: XCTestCase {
    func testBundledNordicFirmware() async throws {
        let revision = try XCTUnwrap(RelayFirmware.bundled)
        XCTAssertGreaterThanOrEqual(try XCTUnwrap(RelayFirmware.build(revision)), 112)
        XCTAssertNoThrow(try RelayFirmware.openPackage())
        for old in ["1.0.99-2026-10-01", "1.1.109-2026-12-16", "1.1.110-2026-12-21", "1.1.111-2026-12-21"] {
            XCTAssertTrue(RelayFirmware.canUpdate(old, to: revision))
        }
        for other in [revision, "1.1.999-2027-01-01", "ESP32S3 1.5.2 no-sleep", "1.0.", "", "0.2.0"] {
            XCTAssertFalse(RelayFirmware.canUpdate(other, to: revision))
        }
        XCTAssertNil(RelayFirmware.revision(Data("<firmware-revision>wrong</firmware-revision>".utf8)))
    }

    func testShortcutProtocol() async throws {
        for name in ["A", "Manina #2", RelayShortcut.original, String(repeating: "X", count: 48)] {
            let packets = try RelayShortcut.packets(for: name)
            var assembled = Data()
            for packet in packets {
                XCTAssertEqual(Array(packet.prefix(4)), [0xf4, 1, UInt8(assembled.count), UInt8(name.utf8.count)])
                XCTAssertLessThanOrEqual(packet.count, 10)
                assembled.append(packet.dropFirst(4))
            }
            XCTAssertEqual(assembled, Data(name.utf8))
            var reader = RelayShortcut.Reader()
            var result: String?
            for i in stride(from: 0, to: assembled.count, by: 8) {
                XCTAssertEqual(reader.query, Data([0xf4, 0, UInt8(i)]))
                var packet = Data([0xf4, 1, UInt8(i), UInt8(assembled.count)])
                packet += assembled.dropFirst(i).prefix(8)
                packet += Data(repeating: 0, count: 12-packet.count)
                XCTAssertNil(try reader.accept(packet))
                packet[1] = 0
                result = try reader.accept(packet)
            }
            XCTAssertEqual(result, name)
        }
        for name in ["", " test", "test ", "☀️", "a\nb", String(repeating: "a", count: 49)] {
            XCTAssertThrowsError(try RelayShortcut.packets(for: name))
        }
        var reader = RelayShortcut.Reader()
        XCTAssertThrowsError(try reader.accept(Data([0xf4,0,1,4])+Data(repeating: 0, count: 8)))
        XCTAssertThrowsError(try reader.accept(Data()))
    }

    func testManinaDisablesAutomaticShortcutsByDefault() async throws {
        let suite = "relay-default-" + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        var current = false
        var reads = 0, writes = 0
        func connect(supported: Bool = true) async throws {
            try await RelayPowerPreference.applyDefault(supported: supported, defaults: defaults) {
                reads += 1
                return current
            } disableShortcuts: {
                writes += 1
                current = true
            }
        }
        try await connect(supported: false)
        XCTAssertEqual(reads, 0)
        XCTAssertEqual(writes, 0)
        try await connect()
        XCTAssertTrue(current)
        try await connect()
        XCTAssertEqual(reads, 2)
        XCTAssertEqual(writes, 1)
        current = false
        RelayPowerPreference.remember(keepOn: false, defaults: defaults)
        try await connect()
        XCTAssertFalse(current)
        XCTAssertEqual(writes, 1)
        RelayPowerPreference.remember(keepOn: true, defaults: defaults)
        try await connect()
        XCTAssertTrue(current)
        XCTAssertEqual(writes, 2)
    }

    func testLeaveAssistiveTouchOn() async throws {
        for enabled in [false, true] {
            XCTAssertEqual(RelayShortcut.policyPacket(keepOn: enabled), Data([0xf4,2,enabled ? 1 : 0]))
            var reader = RelayShortcut.Reader(includePolicy: true)
            XCTAssertEqual(reader.query, Data([0xf4,3,0]))
            var packet = Data([0xf4,0x81,0,4,84,101,115,116,0,0,0,0])
            XCTAssertNil(try reader.accept(packet))
            XCTAssertNil(reader.keepOn)
            packet[1] = enabled ? 0x82 : 0x80
            XCTAssertEqual(try reader.accept(packet), "Test")
            XCTAssertEqual(reader.keepOn, enabled)
        }
        var reader = RelayShortcut.Reader(includePolicy: true)
        XCTAssertThrowsError(try reader.accept(Data([0xf4,0,0,1,65,0,0,0,0,0,0,0])))
        var ledger = RelayCommandCompletion(sequence: 0)
        let manual = ledger.enqueue(Data([16,2]), revision: 1, now: 0, estimatedFinish: 1, protocolVersion: 3)
        XCTAssertEqual(manual, Data([0xf2,1,0,0,0,16,2]))
    }

    func testLaunchOnlyReceiptAcknowledgesScheduling() async throws {
        var ledger = RelayCommandCompletion(sequence: 0)
        let packet = try XCTUnwrap(ledger.enqueue(Data([16,1]), revision: 1, now: 0, estimatedFinish: 1, protocolVersion: 3))
        XCTAssertEqual(packet, Data([0xf2,1,0,0,0,16,1]))
        let reply = try XCTUnwrap(RelayCommandCompletion.Reply(Data([3,0,1,0,0,0,0,0,0,0,12,0])))
        XCTAssertTrue(ledger.receive(reply)?.success == true)
        XCTAssertNil(ledger.enqueue(Data([16,0]), revision: 2, now: 1, estimatedFinish: 2, protocolVersion: 3))
    }

    func testColdStartScansInsteadOfDialingCachedKeyboard() {
        let keyboard = UUID(), pointer = UUID()
        XCTAssertEqual(RelayReconnect.next(live: nil, restored: false), .scan)
        XCTAssertEqual(RelayReconnect.next(live: .disconnected, restored: true), .scan)
        XCTAssertEqual(RelayReconnect.next(live: .disconnecting, restored: false), .scan)
        // Present the other identity for selection. A matching name isn't proof of identity.
        XCTAssertFalse(RelayReconnect.shouldResume(pointer, saved: keyboard, choosing: false))
        XCTAssertTrue(RelayReconnect.shouldResume(keyboard, saved: keyboard, choosing: false))
        XCTAssertEqual(RelayReconnect.next(live: .disconnected, restored: false), .connect)
    }

    func testSystemHIDNeedsLocalConnectionButRestoredConnectionCanDiscover() {
        XCTAssertEqual(RelayReconnect.next(live: .connected, restored: false), .connect)
        XCTAssertEqual(RelayReconnect.next(live: .connected, restored: true), .discover)
        XCTAssertEqual(RelayReconnect.next(live: .connecting, restored: true), .awaitConnection)
    }

    func testRecoveryLetsUserChooseEvenWhenFailedProfileReappearsFirst() {
        let failed = UUID()
        XCTAssertFalse(RelayReconnect.shouldResume(failed, saved: failed, choosing: true))
        XCTAssertFalse(RelayReconnect.shouldResume(UUID(), saved: failed, choosing: true))
        XCTAssertFalse(RelayReconnect.shouldResume(failed, saved: nil, choosing: true))
    }

    func testRelaySetupChecksPointerBeforeSharing() {
        XCTAssertEqual(OnboardingView.sequence(for: .unibrows), [.connect, .act, .see, .brain])
        XCTAssertEqual(OnboardingView.sequence(for: .esp32), [.connect, .see, .act, .brain])
    }

    func testSetupShowsBluetoothRecoveryBeforeStaleResults() {
        XCTAssertEqual(RelaySetupPhase.discovery(state: .unauthorized, scanning: true, count: 1), .permission)
        XCTAssertEqual(RelaySetupPhase.discovery(state: .poweredOff, scanning: true, count: 1), .bluetoothOff)
        XCTAssertEqual(RelaySetupPhase.discovery(state: .unsupported, scanning: false, count: 0), .unavailable)
        XCTAssertEqual(RelaySetupPhase.discovery(state: .resetting, scanning: false, count: 0), .starting)
    }

    func testSetupShowsRelaysImmediatelyAndKeepsThemAfterScan() {
        XCTAssertEqual(RelaySetupPhase.discovery(state: .poweredOn, scanning: true, count: 0), .searching)
        XCTAssertEqual(RelaySetupPhase.discovery(state: .poweredOn, scanning: false, count: 0), .missing)
        for count in 1...2 {
            for scanning in [false, true] {
                XCTAssertEqual(RelaySetupPhase.discovery(state: .poweredOn, scanning: scanning, count: count), .nearby)
            }
        }
    }

    func testDemoExitKeepsModelAndMatchingHardwarePairing() throws {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let board = BoardLink(mock: true)
        let saved = UUID().uuidString
        defaults.set(true, forKey: MockMode.key)
        defaults.set(saved, forKey: "pairedBoard")
        defaults.set("unibrows", forKey: Hardware.key)
        defaults.set("my-vision-model", forKey: "model")
        board.prepareHardwareAfterDemo(.unibrows, defaults: defaults)
        XCTAssertFalse(defaults.bool(forKey: MockMode.key))
        XCTAssertTrue(defaults.bool(forKey: BoardLink.resumeSetupKey))
        XCTAssertEqual(defaults.string(forKey: "pairedBoard"), saved)
        XCTAssertEqual(defaults.string(forKey: "model"), "my-vision-model")
        XCTAssertEqual(board.hardware, .esp32)
        board.prepareHardwareAfterDemo(.esp32, defaults: defaults)
        XCTAssertNil(defaults.string(forKey: "pairedBoard"))
        XCTAssertEqual(defaults.string(forKey: Hardware.key), "esp32")
    }

    func testSwitchChecksCurrentActivityAtCommit() {
        let app = AppModel.shared
        let wasStarting = app.startingAgent
        defer { app.startingAgent = wasStarting }
        app.startingAgent = true
        let before = app.board.hardware
        XCTAssertNotNil(app.selectHardware(before == .esp32 ? .unibrows : .esp32))
        XCTAssertEqual(app.board.hardware, before)
        app.startingAgent = false
        XCTAssertNil(app.hardwareChangeBlock)
    }

    func testChatReceivesOnlyTheSelectedHardwareCapabilities() {
        let relay = Hardware.unibrows.plannerContext(connected: true, keyboard: false, localCapture: true)
        XCTAssertTrue(relay.contains("AgentRelay") && relay.contains("ReplayKit"))
        XCTAssertTrue(relay.contains("Enable Keyboard"))
        XCTAssertFalse(relay.contains("ESP32"))
        let esp = Hardware.esp32.plannerContext(connected: false, keyboard: nil, localCapture: false)
        XCTAssertTrue(esp.contains("ESP32 Agent") && esp.contains("Screen Mirroring"))
        XCTAssertFalse(esp.contains("AgentRelay"))
        XCTAssertFalse(Hardware.esp32.plannerContext(connected: true, keyboard: nil, localCapture: true).contains("Mirroring"))
    }

    func testHardwareSpecificNamesAndPairingHelp() {
        XCTAssertEqual(BoardName.displayName(saved: "ESP32 Agent", selection: "unibrows"), "AgentRelay")
        XCTAssertEqual(BoardName.displayName(saved: "AgentRelay2KB", selection: "unibrows"), "AgentRelay2KB")
        XCTAssertEqual(BoardName.displayName(saved: "AgentRelay2KB", selection: "esp32"), "ESP32 Agent")
        XCTAssertEqual(BoardName.displayName(saved: "Manina02", selection: "esp32"), "Manina02")
        XCTAssertTrue(Hardware.unibrows.pairingHelp(name: "AgentRelay2KB").contains("AgentRelay2KB"))
        XCTAssertFalse(Hardware.unibrows.pairingHelp(name: "ESP32 Agent").contains("ESP32"))
        XCTAssertTrue(Hardware.esp32.pairingHelp(name: "Manina02").contains("Manina02"))
    }

    func testRelayCheckupDoesNotAskForMirroringOrUSB() {
        var facts = HealthCheck.Facts()
        facts.hardware = .unibrows
        facts.boardChecked = true
        XCTAssertEqual(HealthCheck.verdict(facts).fix, .connect)
        facts.connected = true
        facts.status = BoardStatus(abs: 1, board: "unibrows", hid: "ok", name: "AgentRelay2KB")
        facts.screenRecording = true
        facts.absolute = true
        facts.pointer = .some(.seen)
        facts.model = true
        let rows = HealthCheck.rows(facts)
        XCTAssertFalse(rows.contains { $0.item == .mirroring || $0.detail.contains("USB") })
        XCTAssertTrue(rows.contains { $0.item == .board && $0.detail.contains("AgentRelay2KB") })
        XCTAssertNil(HealthCheck.verdict(facts).fix)
        XCTAssertNil(facts.status?.releaseTarget)
    }

    func testHardwareMigration() async {
        XCTAssertEqual(Hardware.restored(saved: nil, paired: false, name: "ESP32 Agent"), .unibrows)
        XCTAssertEqual(Hardware.restored(saved: nil, paired: true, name: "AgentRelay2KB"), .unibrows)
        XCTAssertEqual(Hardware.restored(saved: nil, paired: true, name: "Manina02"), .esp32)
        XCTAssertEqual(Hardware.restored(saved: "esp32", paired: false, name: "AgentRelay2"), .esp32)
    }

    func testHardwareScanFilters() async {
        let hid = CBUUID(string: "1812")
        XCTAssertEqual(Hardware.esp32.scanServices, [BoardUUID.service])
        XCTAssertEqual(Hardware.unibrows.scanServices, [UnibrowsLink.service, hid])
        let ambiguous = [UnibrowsLink.service, BoardUUID.service]
        XCTAssertFalse(Hardware.esp32.accepts(name: "ESP32 Agent", services: ambiguous))
        XCTAssertFalse(Hardware.unibrows.accepts(name: "AgentRelay2", services: ambiguous))
        XCTAssertTrue(Hardware.unibrows.accepts(name: "AgentRelay2KB", services: [hid]))
        XCTAssertTrue(Hardware.unibrows.accepts(name: "", services: [UnibrowsLink.service]))
        XCTAssertFalse(Hardware.unibrows.accepts(name: "Mouse", services: [hid]))
        XCTAssertFalse(Hardware.unibrows.accepts(name: "AgentRelay2", services: [BoardUUID.service]))
        XCTAssertTrue(Hardware.esp32.accepts(name: "Custom", services: [BoardUUID.service]))
        XCTAssertFalse(Hardware.esp32.accepts(name: "AgentRelay2KB", services: [hid, UnibrowsLink.service]))
    }

    func testBoardIdentity() async {
        var status = BoardStatus()
        status.abs = 1
        status.hid = "ok"
        XCTAssertFalse(status.absolutePointer)
        status.board = "unibrows"
        XCTAssertTrue(status.absolutePointer)
        XCTAssertTrue(status.inputReady)
        XCTAssertNil(status.releaseTarget)
        XCTAssertFalse(status.pointerSwitchable)
    }
    func testKeys() async {
        XCTAssertEqual(UnibrowsLink.key("cmd+space"), Data([11,8,44]))
        XCTAssertEqual(UnibrowsLink.key("ctrl+shift+a"), Data([11,3,4]))
        XCTAssertEqual(UnibrowsLink.key("enter"), Data([11,0,40]))
        XCTAssertNil(UnibrowsLink.key("foo+q"))
        XCTAssertTrue(RelayTyping.supportsPacked("1.1.109-2026-12-16",name:"AgentRelay2KB"))
        XCTAssertFalse(RelayTyping.supportsPacked("1.1.109-2026-12-16",name:"AgentRelay2"))
    }
    func testRelativeDrag() async throws {
        let size = CGSize(width:1206,height:2622)
        let up = try XCTUnwrap(UnibrowsLink.travel(from:CGPoint(x:0.5,y:0.8),to:CGPoint(x:0.5,y:0.4),size:size))
        XCTAssertEqual(up[0],1)
        XCTAssertEqual(up[1],0)
        XCTAssertLessThan(Int8(bitPattern:up[2]),0)
        XCTAssertGreaterThan(up[3],0)
        XCTAssertNil(UnibrowsLink.travel(from:.zero,to:.zero,size:size))
    }
    func testReceipt() async throws {
        let click = try XCTUnwrap(AbsolutePointerCommand.click(x:0.5,y:1,width:1,height:1))
        var ledger = RelayCommandCompletion(sequence:9)
        let bytes = ledger.enqueue(click,revision:1,now:0,estimatedFinish:0.2,protocolVersion:3)
        XCTAssertEqual(bytes, Data([0xf2,10,0,0,0,0x14,0,64,255,127]))
        let ack = try XCTUnwrap(RelayCommandCompletion.Reply(Data([3,0,10,0,0,0,3,0,0,0,12,0])))
        XCTAssertTrue(ledger.receive(ack)?.success == true)
        XCTAssertNil(ledger.receive(ack))
    }
}
