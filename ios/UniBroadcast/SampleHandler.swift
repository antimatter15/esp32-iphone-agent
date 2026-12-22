import ReplayKit
import CoreImage
import ImageIO
import UniformTypeIdentifiers

// Only a run that armed the picker can receive frames. Keep one protected
// JPEG and a separate liveness marker for displays with no redraws.
final class SampleHandler: RPBroadcastSampleHandler {
    private let context = CIContext(options: [.cacheIntermediates: false])
    private var folder: URL?
    private var timer: DispatchSourceTimer?
    private var last = 0.0
    private var paused = false
    private let queue = DispatchQueue(label: "uni.broadcast")
    override func broadcastStarted(withSetupInfo setupInfo: [String: NSObject]?) {
        guard let group = Bundle.main.infoDictionary?["IAAppGroup"] as? String,
              let base = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: group),
              let request = try? String(contentsOf: base.appendingPathComponent("request"), encoding: .utf8),
              let id = UUID(uuidString: request) else { return end() }
        let dir = base.appendingPathComponent(id.uuidString)
        queue.sync {
            folder = dir
            let timer = DispatchSource.makeTimerSource(queue: queue)
            self.timer = timer
            timer.schedule(deadline: .now(), repeating: .milliseconds(400))
            timer.setEventHandler { [weak self] in
                guard let self else { return }
                guard let stamp = try? dir.appendingPathComponent("lease").resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate,
                      stamp.timeIntervalSinceNow > -8 else { return self.end() }
                if !self.paused { try? Data().write(to: dir.appendingPathComponent("live"), options: .atomic) }
            }
            timer.resume()
        }
    }
    private func end() {
        timer?.cancel()
        folder = nil
        finishBroadcastWithError(NSError(domain: "UniManina", code: 1, userInfo: [NSLocalizedDescriptionKey: "Screen sharing ended. Start a task in Uni Manina to share again."]))
    }
    private func clear() {
        guard let folder else { return }
        for name in ["live","frame"] { try? FileManager.default.removeItem(at: folder.appendingPathComponent(name)) }
    }
    override func broadcastFinished() { queue.sync { timer?.cancel(); clear(); folder = nil } }
    override func broadcastPaused() { queue.sync { paused = true; clear() } }
    override func broadcastResumed() { queue.sync { paused = false } }
    override func processSampleBuffer(_ sampleBuffer: CMSampleBuffer, with type: RPSampleBufferType) {
        guard type == .video, let pixels = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        queue.sync {
            guard !paused, let folder, CACurrentMediaTime() - last >= 0.12 else { return }
            last = CACurrentMediaTime()
            autoreleasepool {
                let orient = CMGetAttachment(sampleBuffer, key: RPVideoSampleOrientationKey as CFString, attachmentModeOut: nil) as? NSNumber
                let image = CIImage(cvPixelBuffer: pixels).oriented(forExifOrientation: orient?.int32Value ?? 1)
                let scale = min(1, 960 / image.extent.width)
                let resized = image.transformed(by: .init(scaleX: scale, y: scale))
                guard let jpeg = context.jpegRepresentation(of: resized, colorSpace: CGColorSpaceCreateDeviceRGB(),
                    options: [CIImageRepresentationOption(rawValue: kCGImageDestinationLossyCompressionQuality as String): 0.82]) else { return }
                try? jpeg.write(to: folder.appendingPathComponent("frame"), options: [.atomic,.completeFileProtection])
            }
        }
    }
}
