import XCTest
@testable import IPhoneAgent

@MainActor final class UnibrowsTests: XCTestCase {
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
