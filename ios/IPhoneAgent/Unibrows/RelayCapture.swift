import UIKit
import ReplayKit
import BackgroundTasks

@MainActor final class RelayCapture: ObservableObject, ScreenSource {
    @Published private(set) var frame: Data?
    private(set) var updated = 0.0
    private(set) var capturedAt = 0.0
    private var folder: URL?
    private var poll: Task<Void,Never>?
    private var picker: RPSystemBroadcastPickerView?
    private var lastBeat = 0.0
    private var lease = 0.0
    private var started = false
    private var job: BGTask?
    private var jobID: String?
    var connected: () -> Bool = { false }
    var onEnd: () -> Void = {}
    var aspect: Double { DeviceScreen.aspect }
    var sharing: Bool { folder != nil && frame != nil && now() - lastBeat < 2 }
    var live: Bool { sharing && connected() }
    func checkAvailability() throws {
        if !sharing { throw ScreenCaptureError(message: "Screen sharing stopped. Start a new run.") }
    }
    private func armBackground(_ id: String) {
        guard #available(iOS 26, *) else { return }
        let key = Bundle.main.bundleIdentifier! + ".run." + id
        jobID = key
        guard BGTaskScheduler.shared.register(forTaskWithIdentifier: key, using: .main, launchHandler: { [weak self] task in
            Task { @MainActor in
                guard let self, self.jobID == key, let run = task as? BGContinuedProcessingTask else {
                    task.setTaskCompleted(success: false); return
                }
                self.job = run
                run.progress.totalUnitCount = 1_000_000
                run.expirationHandler = { [weak self] in
                    Task { @MainActor in
                        guard let self, self.jobID == key else { return }
                        self.stop(success: false)
                        self.onEnd()
                    }
                }
            }
        }) else { return }
        let request = BGContinuedProcessingTaskRequest(identifier: key, title: "Uni Manina", subtitle: "Using the screen and Bluetooth relay")
        request.strategy = .fail
        do { try BGTaskScheduler.shared.submit(request) }
        catch { DebugLog.write("ReplayKit background request: \(error.localizedDescription)") }
    }
    func start() async throws {
        if sharing { return }
        guard UIApplication.shared.applicationState == .active,
              let window = UIApplication.shared.connectedScenes.compactMap({ ($0 as? UIWindowScene)?.keyWindow }).first,
              let base = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: KeyboardBridge.group) else {
            throw ScreenCaptureError(message: "Open Uni Manina to start sharing. Check App Group signing.")
        }
        let id = UUID().uuidString
        let dir = base.appendingPathComponent(id)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
        folder = dir
        do {
            try id.write(to: base.appendingPathComponent("request"), atomically: true, encoding: .utf8)
            try Data().write(to: dir.appendingPathComponent("lease"))
            armBackground(id)
            let view = RPSystemBroadcastPickerView(frame: CGRect(x: 0, y: 0, width: 44, height: 44))
            view.preferredExtension = Bundle.main.bundleIdentifier! + ".broadcast"
            view.showsMicrophoneButton = false
            view.alpha = 0.02
            window.addSubview(view)
            picker = view
            defer { view.removeFromSuperview(); picker = nil }
            guard let button = view.subviews.compactMap({ $0 as? UIButton }).first else {
                throw ScreenCaptureError(message: "Open Control Center and choose Uni Manina under Screen Recording.")
            }
            button.sendActions(for: .touchUpInside)
            poll = Task { [weak self] in
                while !Task.isCancelled {
                    guard self?.folder == dir else { return }
                    self?.read(dir)
                    try? await Task.sleep(for: .milliseconds(85))
                }
            }
            let until = now() + 45
            while !sharing || UIApplication.shared.applicationState != .active {
                guard folder == dir, now() < until else { throw ScreenCaptureError(message: "Screen sharing did not start. Tap Start Broadcast in the system picker.") }
                try await Task.sleep(for: .milliseconds(150))
            }
            started = true
        } catch {
            if folder == dir { stop(success: false) }
            throw error
        }
    }
    private func read(_ dir: URL) {
        if now() - lease > 0.8 {
            try? Data().write(to: dir.appendingPathComponent("lease"), options: .atomic)
            lease = now()
        }
        func stamp(_ name: String) -> Double {
            (try? dir.appendingPathComponent(name).resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate?.timeIntervalSince1970) ?? 0
        }
        lastBeat = stamp("live")
        let at = stamp("frame")
        if started && (now() - lastBeat > 2 || at == 0) {
            stop(success: false)
            onEnd()
            return
        }
        if at > capturedAt, let data = try? Data(contentsOf: dir.appendingPathComponent("frame")) {
            updated = now(); capturedAt = at
            frame = data
            if #available(iOS 26, *), let task = job as? BGContinuedProcessingTask {
                task.progress.completedUnitCount += 1
            }
        }
    }
    func stop(success: Bool = true) {
        poll?.cancel(); poll = nil
        if let folder {
            try? FileManager.default.removeItem(at: folder.deletingLastPathComponent().appendingPathComponent("request"))
            try? FileManager.default.removeItem(at: folder)
        }
        if let jobID { BGTaskScheduler.shared.cancel(taskRequestWithIdentifier: jobID) }
        jobID = nil
        job?.setTaskCompleted(success: success); job = nil
        folder = nil; frame = nil; started = false
        capturedAt = 0; updated = 0; lastBeat = 0
    }
}
