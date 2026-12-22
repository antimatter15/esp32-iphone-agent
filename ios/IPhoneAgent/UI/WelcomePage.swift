import SwiftUI

/// Hardware previews are local to setup. Only the final action changes pairing and grants consent.
struct WelcomePage: View {
    let accepted: Bool
    @Binding var hardware: Hardware
    let primaryTitle: LocalizedStringKey
    let primaryEnabled: Bool
    let primary: () -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.dynamicTypeSize) private var typeSize
    @Environment(\.colorScheme) private var scheme
    @Environment(\.scenePhase) private var phase
    @State private var lowPower = ProcessInfo.processInfo.isLowPowerModeEnabled
    @State private var page = 0
    @GestureState private var dragging = false
    @State private var drag: Double = 0

    private static let frames: [(title: LocalizedStringKey, detail: LocalizedStringKey)] = [
        ("Meet Uni Manina", "You choose the task. Manina uses a small device to tap and type on your iPhone."),
        ("Choose your hardware", ""),
        ("What the AI sees", "With your permission, your AI provider receives your task and a screenshot at each step."),
        ("Set up Manina", "Connect your device, check the pointer and choose the AI model that will guide your tasks.")
    ]
    private var last: Int { Self.frames.count - 1 }
    private var handoff: Bool { page == last }
    private var still: Bool { reduceMotion || lowPower }
    private var progress: Double { min(Double(last), max(0, Double(page) + (still ? 0 : drag))) }
    private var spring: Animation? { still ? nil : .interactiveSpring(response: 0.52, dampingFraction: 0.86) }

    var body: some View {
        GeometryReader { proxy in
            VStack(spacing: 0) {
                header
                ScrollView {
                    VStack(spacing: 0) {
                        WelcomeStage(progress: progress, moving: !still && phase == .active, selection: hardware == .unibrows ? 0 : 1)
                            .frame(height: stageHeight(proxy.size))
                            .accessibilityHidden(true)
                        indicator
                        if handoff {
                            setup
                        } else {
                            ZStack {
                                ForEach(0..<last, id: \.self) { index in
                                    caption(index)
                                        .opacity(max(0, 1 - 2 * abs(progress - Double(index))))
                                        .allowsHitTesting(index == page)
                                        .accessibilityHidden(index != page)
                                }
                            }
                        }
                    }
                    .padding(.bottom, Space.l)
                    .frame(maxWidth: .infinity, minHeight: max(0, proxy.size.height - 148))
                    .contentShape(Rectangle())
                }
                .scrollBounceBehavior(.basedOnSize)
                .simultaneousGesture(swipe(width: proxy.size.width))
                .onValueChange(of: dragging) { _, active in
                    if !active && drag != 0 { withAnimation(spring) { drag = 0 } }
                }
                if !handoff || primaryEnabled {
                    Button {
                        if handoff { primary() } else { select(page + 1) }
                    } label: {
                        HStack(spacing: Space.s) {
                            Text(handoff ? primaryTitle : "Continue")
                            if !handoff && !typeSize.isAccessibilitySize {
                                Image(systemName: "arrow.right").accessibilityHidden(true)
                            }
                        }
                        .padding(.vertical, Space.xs)
                    }
                    .buttonStyle(BigButton(tint: Palette.ink, ink: Palette.background))
                    .accessibilityIdentifier(handoff ? "welcome-start" : "welcome-next")
                    .padding(.top, Space.s)
                    .padding(.bottom, Space.l)
                }
            }
            .padding(.horizontal, Space.xl)
            .padWidth(560)
        }
        .tint(Palette.ink)
        .background((scheme == .dark ? Color(white: 0.08) : Color(red: 0.967, green: 0.963, blue: 0.95)).ignoresSafeArea())
        .onReceive(NotificationCenter.default.publisher(for: .NSProcessInfoPowerStateDidChange)) { _ in
            lowPower = ProcessInfo.processInfo.isLowPowerModeEnabled
        }
    }

    private func stageHeight(_ size: CGSize) -> CGFloat {
        let fraction = typeSize.isAccessibilitySize ? 0.2 : handoff ? 0.33 : 0.46
        return min(size.width * 1.1, min(510, max(160, size.height * fraction)))
    }

    private var header: some View {
        HStack(spacing: Space.s) {
            if page > 0 {
                Button { select(page - 1) } label: {
                    Label("Back", systemImage: "chevron.left").labelStyle(.iconOnly)
                        .frame(width: 44, height: 44)
                }
                .padding(.leading, -Space.m)
            }
            if !typeSize.isAccessibilitySize {
                Text(verbatim: "Manina").font(.title2.bold()).tracking(-0.8)
            }
            Spacer()
            if !handoff {
                Button("Skip intro") { select(last) }
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(.secondary)
                    .frame(minHeight: 44)
                    .accessibilityIdentifier("welcome-skip")
            }
        }
        .buttonStyle(.plain)
        .frame(minHeight: 52)
    }

    private var indicator: some View {
        HStack(spacing: 6) {
            ForEach(Self.frames.indices, id: \.self) { index in
                Capsule()
                    .fill(Palette.ink.opacity(index == page ? 1 : 0.18))
                    .frame(width: index == page ? 22 : 6, height: 6)
            }
        }
        .frame(height: 44)
        .accessibilityElement()
        .accessibilityLabel(Text("Step \(page + 1) of \(Self.frames.count)"))
        .accessibilityAdjustableAction { direction in
            select(page + (direction == .increment ? 1 : -1))
        }
    }

    private func caption(_ index: Int) -> some View {
        VStack(spacing: Space.m) {
            Text(Self.frames[index].title)
                .font(index == 1 ? .title.bold() : .largeTitle.bold())
                .tracking(-0.9)
                .accessibilityAddTraits(.isHeader)
            if index == 1 {
                HardwarePicker(hardware: $hardware)
            } else {
                Text(Self.frames[index].detail)
                    .font(.body)
                    .foregroundStyle(.secondary)
            }
        }
        .multilineTextAlignment(.center)
        .frame(maxWidth: 350)
        .fixedSize(horizontal: false, vertical: true)
        .padding(.horizontal, Space.s)
    }

    private var setup: some View {
        VStack(spacing: Space.l) {
            caption(last)
            Button { select(1) } label: {
                HStack {
                    Text(verbatim: hardware.title).font(.headline)
                    Spacer()
                    Text("Change hardware").font(.subheadline)
                    Image(systemName: "chevron.right").font(.caption.bold())
                }
                .padding(.horizontal, Space.m)
                .frame(minHeight: 48)
                .background(.primary.opacity(0.055), in: RoundedRectangle(cornerRadius: 16))
            }
            .accessibilityIdentifier("change-hardware")
            Panel {
                if accepted {
                    DisclosureGroup {
                        risks
                    } label: { riskTitle }
                } else {
                    riskTitle
                    risks
                }
            }
        }
    }

    private var riskTitle: some View {
        Label("Privacy and risks", systemImage: "exclamationmark.shield").font(.body.weight(.semibold))
    }

    private var risks: some View {
        Text(Disclaimer.text).font(.footnote).foregroundStyle(.secondary).padding(.top, Space.s)
    }

    private func swipe(width: CGFloat) -> some Gesture {
        DragGesture(minimumDistance: 16)
            .updating($dragging) { _, active, _ in active = true }
            .onChanged { value in
                guard abs(value.translation.width) > abs(value.translation.height) else { return }
                drag = min(1, max(-1, -value.translation.width / max(1, width * 0.8)))
            }
            .onEnded { value in
                guard abs(value.translation.width) > abs(value.translation.height),
                      abs(value.predictedEndTranslation.width) > width * 0.24 else { return }
                select(page + (value.translation.width < 0 ? 1 : -1))
            }
    }

    private func select(_ index: Int) {
        guard Self.frames.indices.contains(index), index != page else { return }
        withAnimation(spring) {
            drag = 0
            page = index
        }
        Haptics.tick()
    }
}

struct HardwarePicker: View {
    @Binding var hardware: Hardware
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.dynamicTypeSize) private var typeSize
    @Namespace private var highlight

    var body: some View {
        VStack(spacing: Space.m) {
            let layout = typeSize.isAccessibilitySize ? AnyLayout(VStackLayout(spacing: 4)) : AnyLayout(HStackLayout(spacing: 4))
            layout {
                ForEach(Hardware.allCases) { choice in
                    let selected = hardware == choice
                    Button {
                        guard !selected else { return }
                        Haptics.tick()
                        let still = reduceMotion || ProcessInfo.processInfo.isLowPowerModeEnabled
                        withAnimation(still ? nil : .spring(response: 0.56, dampingFraction: 0.83)) { hardware = choice }
                    } label: {
                        HStack(spacing: 5) {
                            if selected { Image(systemName: "checkmark").font(.caption.bold()) }
                            Text(verbatim: choice.title).font(.subheadline.weight(.semibold))
                        }
                        .foregroundStyle(selected ? Palette.background : Palette.ink)
                        .frame(maxWidth: .infinity, minHeight: 46)
                        .background {
                            if selected {
                                Capsule().fill(Palette.ink).matchedGeometryEffect(id: "choice", in: highlight)
                            }
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityAddTraits(selected ? .isSelected : [])
                    .accessibilityIdentifier("hardware-" + choice.rawValue)
                }
            }
            .padding(4)
            .background(.primary.opacity(0.07), in: RoundedRectangle(cornerRadius: 27))
            Text(hardware == .unibrows
                 ? "Look for AgentRelay2 or AgentRelay2KB in Bluetooth. Your iPhone shares the screen."
                 : "A USB-powered ESP32 board. Use Screen Mirroring or supported iPhone screen recording.")
                .font(.body)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .transaction { $0.animation = nil }
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}

enum HardwareNotice: Identifiable {
    case busy(String), restart(Hardware)
    var id: String { message }

    private var message: String {
        switch self {
        case .busy(let reason): return reason
        case .restart(let choice):
            return String(localized: "Saved \(choice.title). Swipe up to close Uni Manina in the app switcher, then reopen it to connect. This session still uses demo data.")
        }
    }

    var alert: Alert {
        switch self {
        case .busy:
            return Alert(title: Text("Can’t switch right now"), message: Text(verbatim: message), dismissButton: .default(Text("OK")))
        case .restart:
            return Alert(title: Text("Reopen Uni Manina"), message: Text(verbatim: message), dismissButton: .default(Text("OK")))
        }
    }
}

/// Keep previews local until the user commits, including when a board is already paired.
struct HardwareSheet: View {
    @ObservedObject var app: AppModel
    @State private var selection: Hardware
    @State private var notice: HardwareNotice?
    init(app: AppModel) {
        self.app = app
        _selection = State(initialValue: app.board.pickerSelection)
    }

    @Environment(\.dismiss) private var dismiss
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.scenePhase) private var phase

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: Space.l) {
                    WelcomeStage(progress: 1, moving: !reduceMotion && phase == .active && !ProcessInfo.processInfo.isLowPowerModeEnabled,
                                 selection: selection == .unibrows ? 0 : 1)
                        .frame(height: 290)
                        .accessibilityHidden(true)
                    HardwarePicker(hardware: $selection)
                    if MockMode.on {
                        Text("Demo simulates an ESP32 Agent. Choose your real device here, then quit and reopen Uni Manina.")
                            .font(.subheadline).foregroundStyle(.secondary)
                    } else if selection != app.board.hardware && app.board.pairedID != nil {
                        Text("Switching disconnects the current device. It stays paired in iOS.")
                            .font(.footnote).foregroundStyle(.secondary)
                    }
                }
                .padding(.horizontal, Space.xl)
                .padWidth(420)
            }
            .navigationTitle("Choose your hardware")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } } }
            .safeAreaInset(edge: .bottom) {
                BottomBar {
                    Button(MockMode.on ? "Leave Demo and Use \(selection.title)" : "Use \(selection.title)") {
                        if let result = app.selectHardware(selection) {
                            notice = result
                            return
                        }
                        app.board.scan()
                        dismiss()
                    }
                    .buttonStyle(BigButton(tint: Color(uiColor: .label), ink: Palette.background))
                    .alert(item: $notice) { $0.alert }
                }
            }
        }
        .tint(Palette.ink)
    }
}
