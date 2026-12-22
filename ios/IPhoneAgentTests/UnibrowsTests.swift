import XCTest
import CoreBluetooth
@testable import IPhoneAgent

@MainActor final class UnibrowsTests: XCTestCase {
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
