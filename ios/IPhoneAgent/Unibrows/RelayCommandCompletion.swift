import Foundation

/// Optional ESP32 v1 completion protocol. A completion proves HID emission,
/// not that iOS rendered the pointer or activated a control.
nonisolated struct RelayCommandCompletion {
    struct Pending {
        let protocolVersion: UInt8
        let sequence: UInt32
        let revision: UInt64
        let command: UInt8
        let sentAt: TimeInterval
        let deadline: TimeInterval
        let mouseReports: Int
        let keyboardReports: Int
        let packet:Data
        var retries=0
        var lastRetryAt:TimeInterval?
        var firstRetryAt:TimeInterval?

        /// The firmware waits the requested interval BETWEEN reports. An exact
        /// receipt arriving before even the first retry could emit them all
        /// must describe the original transmission. This removes only the
        /// speculative retry fence; it grants no rendered-position evidence.
        func completedBeforeAnyRetryCouldEmit(at receivedAt:TimeInterval)->Bool {
            let bytes=Array(packet.dropFirst(5))
            guard protocolVersion==3,command==1,mouseReports>1,keyboardReports==0,
                  bytes.count==5,let firstRetryAt,receivedAt>=firstRetryAt else {return false}
            // millis() rounds each firmware wait to a millisecond boundary.
            // Subtract one millisecond PER gap; ignore notify overhead entirely.
            let minimumDuration=Double(mouseReports-1)*Double(max(0,Int(bytes[4])-1))/1000
            return receivedAt-firstRetryAt+0.002<minimumDuration
        }
    }
    struct Reply {
        let protocolVersion: UInt8
        let connectionIntervalMilliseconds: Double?
        let sequence: UInt32
        let status: UInt8
        let mouseReports: Int
        let keyboardReports: Int
        init?(_ data: Data) {
            let bytes = Array(data)
            guard bytes.count == 10 && bytes[0] == 1 || bytes.count == 12 && (bytes[0] == 2 || bytes[0] == 3),
                  [UInt8(0), 1, 255].contains(bytes[1]) else { return nil }
            protocolVersion=bytes[0]
            let units=bytes.count==12 ? Int(bytes[10]) | Int(bytes[11]) << 8:0
            guard units==0 || (6...3200).contains(units) else {return nil}
            connectionIntervalMilliseconds=units==0 ? nil:Double(units)*1.25
            sequence = (0..<4).reduce(UInt32(0)) { $0 | UInt32(bytes[2+$1]) << (8*$1) }
            status = bytes[1]
            mouseReports = Int(bytes[6]) | Int(bytes[7]) << 8
            keyboardReports = Int(bytes[8]) | Int(bytes[9]) << 8
            if status == 255 {
                guard sequence == 0, mouseReports == 0, keyboardReports == 0 else { return nil }
            } else if sequence == 0 { return nil }
        }
    }
    private var sequence: UInt32
    private var lastReadback: (sequence:UInt32,at:TimeInterval,awaitingValue:Bool)?
    private(set) var pending: [Pending] = []
    init(sequence: UInt32 = UInt32.random(in: 1...UInt32.max)) { self.sequence = sequence }
    // iOS may retain its HID connection when an app/extension restarts. The
    // initial V3 read can therefore contain this connection's last receipt.
    // Continue its sequence instead of reusing an old command ID.
    mutating func continueSequence(after completed:UInt32) {
        guard pending.isEmpty,completed != 0 else {return}
        sequence=completed
    }
    mutating func reset() { pending.removeAll();lastReadback=nil } // Never reuse a sequence on reconnect.
    /// Ask for the last receipt after an unusually slow notification. This
    /// reads metadata only; it never repeats an input command. The same exact
    /// sequence/order/report-count checks apply to the returned packet.
    mutating func readbackDue(now:TimeInterval,writePending:Bool=false,
                             transportFinish:TimeInterval = -.infinity)->UInt64? {
        // Once only the last command remains, the readable completion value
        // cannot skip an outstanding predecessor. Read shortly after its
        // expected finish, allowing ordinary notification delivery to drain
        // first. Polling every otherwise healthy command adds ATT traffic
        // ahead of the next input; delayed notifications still get a bounded
        // metadata read before the original completion deadline.
        // Reads never resend HID input or complete a command themselves;
        // receive still requires its exact sequence and report counts.
        let single=pending.count==1
        // Core Bluetooth serializes ATT writes and reads. Do not enqueue
        // repeated reads behind an unacknowledged write or a read that has
        // not returned; that backlog delayed subsequent movement commands.
        // A lone v2 command has no predecessor to skip. Once its estimated
        // emission plus three 15ms link events have elapsed, recover a delayed
        // notification with one metadata read. Atomic clicks now also use the
        // counted completion transport, so this cannot queue behind their
        // ATT write. A returned value still proves nothing until receive()
        // validates the exact sequence, status and complete report counts.
        // A short V3 burst should have emitted by the transport estimate.
        // Read a missing receipt then, rather than adding another three link
        // events before discovering a lost write. Normal notifications still
        // drain first; this read never repeats input. A retry remains V3-only
        // and waits for this reply, retaining all exact completion checks.
        let shortV3Burst=single && pending.first.map {
            $0.protocolVersion==3 && $0.command==1 && (2...4).contains($0.mouseReports)
                && $0.keyboardReports==0
        } == true
        let finishGrace=shortV3Burst ? 0:single ? 0.045:0.12
        // A lone movement report has no predecessor to skip and usually
        // completes in a few link events. Recover its delayed metadata after
        // 75ms, still respecting expected emission plus 45ms. The old 120ms
        // floor made a one-report correction wait 207ms for its receipt.
        // Longer bursts/clicks and an outstanding ATT operation keep their
        // original grace. Reading never emits or repeats input.
        let shortMove=single && pending.first.map {
            $0.command==1 && $0.mouseReports==1 && $0.keyboardReports==0
        } == true
        let minimumAge=shortV3Burst ? 0.10:single ? (shortMove ? 0.075:0.12):0.25
        guard !writePending,now>=transportFinish+finishGrace,
              lastReadback.map({!$0.awaitingValue || now-$0.at>=0.25}) != false,
              let first=pending.first,first.protocolVersion>=2,now<first.deadline,
              now>=max(first.sentAt+minimumAge,first.deadline-0.8+finishGrace),
              lastReadback.map({$0.sequence != first.sequence || now-$0.at>=(single ? 0.20:0.25)}) != false else {return nil}
        lastReadback=(first.sequence,now,true)
        return first.revision
    }
    /// Only V3 advertises firmware deduplication. A retry retains the exact
    /// packet, sequence, revision and deadline; it never grants completion.
    /// Restrict retries to one outstanding MOVE, never clicks or atomic drag commands.
    /// Give the metadata read its ordinary reply window first. A delayed
    /// notification with a healthy read needs no retransmission or new fence.
    mutating func retryDue(now:TimeInterval,writePending:Bool,transportFinish:TimeInterval)->Pending? {
        guard !writePending,pending.count==1,pending[0].protocolVersion==3,
              pending[0].command==1,pending[0].retries<2,now<pending[0].deadline,
              now>=max(pending[0].sentAt+0.15,transportFinish+0.06),
              pending[0].lastRetryAt.map({now-$0>=0.15}) != false,
              lastReadback.map({$0.sequence==pending[0].sequence
                && (!$0.awaitingValue || now-$0.at>=0.25)}) == true else {return nil}
        pending[0].retries+=1;pending[0].lastRetryAt=now
        if pending[0].firstRetryAt==nil {pending[0].firstRetryAt=now}
        return pending[0]
    }

    mutating func receivedValue() {
        // Notifications and read replies share Core Bluetooth's callback.
        // Either supplies fresh metadata; neither completes a command without
        // the exact sequence/order/report-count checks in receive().
        if var last=lastReadback {last.awaitingValue=false;lastReadback=last}
    }
    static func supports(_ opcode: UInt8) -> Bool {
        [UInt8(1),2,3,4,5,6,9,10,11,12,15,18,19,20,22,0x18].contains(opcode)
    }

    mutating func enqueue(_ command: Data, revision: UInt64, now: TimeInterval,
                          estimatedFinish: TimeInterval, protocolVersion:UInt8=1) -> Data? {
        let bytes = Array(command)
        guard (1...5).contains(bytes.count), bytes[0] != 0xF0,bytes[0] != 0xF1,bytes[0] != 0xF2,
              (1...3).contains(protocolVersion),pending.count < 64 else { return nil }
        sequence &+= 1
        if sequence == 0 { sequence = 1 }
        let steps = bytes.count > 3 ? max(1, Int(bytes[3])) : 1
        let mice: Int
        let keys: Int
        switch bytes[0] {
        case 18, 20:
            guard bytes.count == 5, bytes[2] < 128, bytes[4] < 128 else { return nil }
            mice = bytes[0] == 20 ? 3 : 1; keys = 0
        case 22:
            guard bytes.count == 1 else { return nil }
            mice = 2; keys = 0
        case 19:
            guard bytes.count == 2, bytes[1] <= 7 else { return nil }
            mice = 1; keys = 0
        case 1, 3: mice = steps; keys = 0
        case 2: mice = steps+2; keys = 0
        case 4, 5: mice = 1; keys = 0
        case 6, 12: mice = 2; keys = 0
        case 9, 10, 15: mice = 0; keys = 1
        case 11: mice = 0; keys = 2
        case 0x18:
            guard protocolVersion == 3, bytes.count >= 2 else { return nil }
            let usages = bytes.dropFirst().map { $0 & 127 }
            guard usages.allSatisfy({ (4...39).contains($0) || (44...49).contains($0)
                || (51...56).contains($0) }) else { return nil }
            mice = 0
            let repeats = zip(usages, usages.dropFirst()).filter { $0 == $1 }.count
            keys = usages.count + repeats + 1 // explicit release at every packet boundary
        case 0x10:
            // Updated Nordic launch-only command. The receipt acknowledges queueing,
            // before Spotlight opens, so no HID reports have been sent yet.
            guard protocolVersion == 3, bytes == [0x10, 1] || bytes == [0x10, 2] else { return nil }
            mice = 0; keys = 0
        default: return nil
        }
        let packet=Data([0xF0+protocolVersion-1]+(0..<4).map { UInt8(truncatingIfNeeded: sequence >> (8*$0)) }+bytes)
        pending.append(.init(protocolVersion:protocolVersion,sequence: sequence, revision: revision, command: bytes[0],
            sentAt: now, deadline: max(now+0.8, estimatedFinish+0.8), mouseReports: mice, keyboardReports: keys,packet:packet))
        return packet
    }

    mutating func receive(_ reply: Reply) -> (command: Pending, success: Bool)? {
        receivedValue()
        guard reply.sequence != 0,
              let index = pending.firstIndex(where: { $0.sequence == reply.sequence }) else { return nil }
        let command = pending[index]
        let ok = index == 0 && reply.status == 0 && reply.protocolVersion==command.protocolVersion
            && reply.mouseReports == command.mouseReports && reply.keyboardReports == command.keyboardReports
        if ok { pending.removeFirst() }
        // The caller tears down the connection on a failed/out-of-order reply.
        return (command, ok)
    }
}
