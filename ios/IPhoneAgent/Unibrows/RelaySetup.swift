import CoreBluetooth
import SwiftUI

/// The connection card owns the recovery action. Only a ready relay gets a
/// Continue button. Never interpret a device name as permission to switch.
enum RelaySetupPhase: Equatable {
    case permission, bluetoothOff, unavailable, starting, searching, missing
    case nearby, connecting, pairing, updating, legacy, switching, ready

    static func discovery(state: CBManagerState, scanning: Bool, count: Int) -> Self {
        switch state {
        case .poweredOff: return .bluetoothOff
        case .unauthorized: return .permission
        case .unsupported: return .unavailable
        case .poweredOn: return count > 0 ? .nearby : scanning ? .searching : .missing
        default: return .starting
        }
    }

    @MainActor static func current(_ board: BoardLink) -> Self {
        if board.updatingRelay { return .updating }
        if board.legacyRelay { return .legacy }
        if board.switchPending { return .switching }
        if board.connected { return .ready }
        if board.linking { return .pairing }
        if board.connecting { return .connecting }
        return discovery(state: board.state, scanning: board.scanning, count: board.found.count)
    }

    var guidance: LocalizedStringKey {
        switch self {
        case .permission: "Allow Bluetooth access so Uni Manina can find your relay."
        case .bluetoothOff: "Turn on Bluetooth in Control Center. The search will start automatically."
        case .unavailable: "Bluetooth isn’t available on this device."
        case .starting: "Keep the relay nearby while Bluetooth starts."
        case .searching, .missing: "Turn on your relay and keep it close to this iPhone."
        case .nearby: "AgentRelay is the Bluetooth name for Unibrows. Choose your relay below."
        case .connecting: "Keep your relay nearby while it connects."
        case .pairing: "Tap Pair if iOS asks. Keep Uni Manina open."
        case .legacy: "Your relay needs a firmware update before it can move the pointer."
        case .updating: "Leave your relay on and keep it close to this iPhone."
        case .switching: "Your relay is restarting. Choose AgentRelay2KB when it appears."
        case .ready: "Next, check that the pointer moves on this iPhone."
        }
    }
}

struct RelaySetupArt: View {
    var progress = 1.0
    var height: CGFloat = 196
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.scenePhase) private var scene
    @Environment(\.dynamicTypeSize) private var size

    var body: some View {
        WelcomeStage(progress: progress, moving: scene == .active && !reduceMotion && !ProcessInfo.processInfo.isLowPowerModeEnabled,
                     selection: 0)
            .frame(height: size.isAccessibilitySize ? 106 : height)
            .accessibilityHidden(true)
    }
}

struct RelaySetupRow: View {
    let icon: String
    let title: LocalizedStringKey
    let detail: LocalizedStringKey
    var success = false
    var busy = false

    var body: some View {
        HStack(spacing: Space.m) {
            ZStack {
                Circle().fill(success ? Palette.ok.opacity(0.12) : Color.primary.opacity(0.055))
                if busy { ProgressView() }
                else { Image(systemName: icon).font(.title3.weight(.medium)).foregroundStyle(success ? Palette.ok : .primary) }
            }
            .frame(width: 44, height: 44)
            .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 3) {
                Text(title).font(.headline)
                Text(detail).font(.subheadline).foregroundStyle(.secondary)
            }
            .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
        }
        .multilineTextAlignment(.leading)
        .accessibilityElement(children: .combine)
    }
}

struct RelayConnectPage: View {
    @ObservedObject var app: AppModel
    @ObservedObject var board: BoardLink
    @ObservedObject var update: RelayUpdater
    @State private var choosing = false
    @State private var help = false
    @State private var options = false
    @Environment(\.dynamicTypeSize) private var typeSize
    @Environment(\.scenePhase) private var scene

    private var phase: RelaySetupPhase { .current(board) }
    private var nearby: [BoardLink.Found] { BoardPick.ordered(board.found) }
    private var canUpdate: Bool {
        guard let version = board.relayVersion else { return false }
        return RelayFirmware.canUpdate(version, to: RelayFirmware.bundled)
    }

    var body: some View {
        VStack(spacing: Space.l) {
            RelaySetupArt(height: phase == .ready || phase == .legacy || phase == .updating ? 116 : 196)
            VStack(spacing: Space.s) {
                Text(phase == .ready ? "Unibrows connected" : phase == .updating ? "Updating Unibrows" : "Connect Unibrows")
                    .font(.title.bold()).tracking(-0.7).accessibilityAddTraits(.isHeader)
                Text(phase.guidance).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            .multilineTextAlignment(.center)
            if phase != .updating && phase != .legacy {
                Panel { connection }
                    .accessibilityIdentifier("relay-connection")
            }
            if phase == .updating || phase == .legacy || (phase == .ready && canUpdate) || !update.message.isEmpty {
                Panel { RelayMaintenance(app: app, board: board, update: update, inSetup: true) }
            }
            if phase == .ready, let relay = board.relay, !relay.keyboard || (RelayFirmware.build(relay.firmware) ?? 0) >= 110 {
                Panel {
                    DisclosureGroup(relay.keyboard ? "Shortcut settings" : "Keyboard and shortcuts", isExpanded: $options) {
                        VStack(alignment: .leading, spacing: Space.m) {
                            RelayDetails(board: board, relay: relay)
                            if (RelayFirmware.build(relay.firmware) ?? 0) >= 110 {
                                Divider()
                                ShortcutEditor(relay: relay).id(ObjectIdentifier(relay))
                            }
                        }.padding(.top, Space.m)
                    }.font(.subheadline.weight(.semibold))
                }
            }
            if phase != .updating && phase != .switching {
                let layout = typeSize.isAccessibilitySize ? AnyLayout(VStackLayout(spacing: 0)) : AnyLayout(HStackLayout(spacing: Space.xl))
                layout { links }
                    .font(.subheadline.weight(.semibold))
            }
        }
        .sheet(isPresented: $choosing) { HardwareSheet(app: app) }
        .sheet(isPresented: $help) { RelaySetupHelp() }
        .onAppear { startSearch() }
        .onValueChange(of: board.state) { startSearch() }
        .onValueChange(of: scene) { if scene == .active { startSearch() } }
        .onValueChange(of: board.connected) { if !board.connected { options = false } }
    }

    private func startSearch() {
        guard !board.scanning, !board.connected else { return }
        board.scan(choosing: board.choosingRelay)
    }

    @ViewBuilder private var links: some View {
        Button { choosing = true } label: {
            Text("Change hardware").frame(minHeight: 44).contentShape(Rectangle())
        }
        Button { help = true } label: {
            Text("Connection help").frame(minHeight: 44).contentShape(Rectangle())
        }
    }

    @ViewBuilder private var connection: some View {
        switch phase {
        case .nearby:
            ForEach(nearby) { device in
                let keyboard = device.name.contains("KB")
                Button { board.pair(device.id) } label: {
                    let layout = typeSize.isAccessibilitySize ? AnyLayout(VStackLayout(alignment: .leading)) : AnyLayout(HStackLayout())
                    layout {
                        RelaySetupRow(icon: keyboard ? "keyboard" : "cursorarrow",
                                      title: "\(device.name)", detail: keyboard ? "Pointer and keyboard" : "Pointer")
                        Text("Connect").font(.subheadline.weight(.semibold))
                            .padding(.horizontal, Space.m).padding(.vertical, Space.s)
                            .foregroundStyle(Palette.background).background(Palette.ink, in: Capsule())
                            .fixedSize(horizontal: true, vertical: false)
                    }.contentShape(Rectangle()).padding(.vertical, Space.xs)
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("relay-connect-\(device.name)")
                if device.id != nearby.last?.id { Divider().padding(.vertical, Space.s) }
            }
        case .ready:
            RelaySetupRow(icon: "checkmark", title: "\(board.name)",
                          detail: board.relay?.keyboard == true ? "Pointer and keyboard ready" : "Pointer ready · Keyboard optional",
                          success: true)
        case .starting, .searching:
            RelaySetupRow(icon: "antenna.radiowaves.left.and.right", title: "Looking for Unibrows…",
                          detail: "Look for AgentRelay2 or AgentRelay2KB.", busy: true)
        case .connecting, .pairing, .switching:
            RelaySetupRow(icon: "link", title: "\(board.name)",
                          detail: phase == .switching ? "Enabling keyboard…" : phase == .pairing ? "Pairing…" : "Connecting…", busy: true)
        case .missing:
            RelaySetupRow(icon: "antenna.radiowaves.left.and.right.slash", title: "No relay found",
                          detail: "Wake the relay, then scan again.")
        case .permission:
            Button("Open Settings") { UIApplication.shared.open(URL(string: UIApplication.openSettingsURLString)!) }
                .buttonStyle(BigButton(tint: Palette.ink, ink: Palette.background))
        case .bluetoothOff:
            RelaySetupRow(icon: "antenna.radiowaves.left.and.right.slash", title: "Bluetooth is off",
                          detail: "You can also turn it on in Settings › Bluetooth.")
        case .unavailable:
            RelaySetupRow(icon: "iphone", title: "Bluetooth required", detail: "Try the demo from Connection help to explore without a relay.")
        case .legacy, .updating: EmptyView()
        }
        if phase == .missing || phase == .nearby || phase == .searching {
            if board.pairingLost {
                Text("In Settings › Bluetooth, forget \(board.name), then pair it again here.")
                    .font(.subheadline).padding(.top, Space.m)
            } else if !board.lastError.isEmpty && !(phase == .nearby && board.lastError.contains("timed out")) && !board.lastError.hasPrefix("No relay found") {
                Text(verbatim: board.lastError).font(.footnote).foregroundStyle(.secondary).padding(.top, Space.m)
            }
        }
        if board.canRescanRelay {
            Divider().padding(.top, Space.m)
            Button(phase == .connecting || phase == .pairing ? "Cancel and scan again" : "Scan Again") { board.rescanRelay() }
                .font(.subheadline.weight(.semibold)).frame(maxWidth: .infinity, minHeight: 44)
                .padding(.bottom, -Space.s)
        }
    }
}

private struct RelaySetupHelp: View {
    @Environment(\.dismiss) private var dismiss
    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: Space.xl) {
                    RelaySetupRow(icon: "power", title: "Relay missing?", detail: "Keep it near this iPhone. Turn it off and on, then tap Scan Again.")
                    RelaySetupRow(icon: "keyboard", title: "Which one do I choose?", detail: "AgentRelay2 moves the pointer. AgentRelay2KB also types. Either works for setup and firmware updates.")
                    RelaySetupRow(icon: "command", title: "A shortcut opens on its own?", detail: "In the original Unibrows app, tap the connection status, then choose Do nothing under On power up. Close that app, restart the relay and update it here.")
                    RelaySetupRow(icon: "link", title: "Pairing keeps failing?", detail: "Check that Bluetooth is on. If iOS reports a lost pairing, forget just that relay in Settings › Bluetooth and reconnect here.")
                    DemoOffer()
                }.padding(Space.xl)
            }
            .navigationTitle("Connection help").navigationBarTitleDisplayMode(.inline)
            .toolbar { Button("Done") { dismiss() } }
        }
    }
}

struct RelaySharingPage: View {
    var body: some View {
        VStack(spacing: Space.m) {
            RelaySetupArt(progress: 2, height: 128)
            Text("Share your screen").font(.title.bold()).tracking(-0.7).accessibilityAddTraits(.isHeader)
            Text("When you run a task, your AI provider receives the task and screenshots.")
                .multilineTextAlignment(.center).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            Panel {
                RelaySetupRow(icon: "rectangle.on.rectangle", title: "Choose Uni Manina", detail: "In the broadcast menu for your first task.")
                Divider().padding(.vertical, Space.m)
                RelaySetupRow(icon: "record.circle", title: "Tap Start Broadcast", detail: "Close anything private first.")
                Divider().padding(.vertical, Space.m)
                RelaySetupRow(icon: "stop.circle", title: "Stop sharing anytime", detail: "Tap the red indicator, then Stop.")
            }
        }
    }
}

struct RelayPointerPage: View {
    @ObservedObject var app: AppModel
    @ObservedObject var board: BoardLink
    @ObservedObject var calibrator: AutoCalibrator
    @ObservedObject var pointer: Pointer
    let reconnect: () -> Void
    @State private var guide = false

    var body: some View {
        VStack(spacing: Space.l) {
            if !board.connected {
                RelaySetupArt()
                Text("Reconnect Unibrows").font(.title.bold())
                Text("Wake your relay to check the pointer.").foregroundStyle(.secondary)
                Button("Reconnect", action: reconnect).buttonStyle(BigButton(tint: Palette.ink, ink: Palette.background))
            } else if calibrator.pointerReady {
                PageHeader(mood: .success, title: "Pointer confirmed", message: "Leave AssistiveTouch on so Unibrows can tap and scroll.")
            } else {
                Text("Check the pointer").font(.title.bold()).accessibilityAddTraits(.isHeader).padding(.top, Space.l)
                Text("In Settings › Accessibility › Touch, turn on AssistiveTouch. Come back here to check it.")
                    .multilineTextAlignment(.center).foregroundStyle(.secondary)
                Panel { PointerSeeCheck(app: app, board: board, calibrator: calibrator, pointer: pointer) }
                DisclosureGroup("Show me how to turn on AssistiveTouch", isExpanded: $guide) {
                    MiniPhoneDemo(kind: .assistiveTouch)
                }.font(.subheadline.weight(.medium))
            }
        }
    }
}
