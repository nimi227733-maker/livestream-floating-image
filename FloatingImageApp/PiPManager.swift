import AVFoundation
import AVKit
import CoreMedia
import UIKit

/// Owns the Picture-in-Picture controller and feeds it the chosen image
/// as a repeating stream of video frames.
///
/// Why PiP: it is the only public iOS API that puts a window on top of
/// other apps (here: Kuaishou). A normal app cannot draw a true overlay
/// over another app, and TrollStore private-entitlement overlays are not
/// a documented/stable route, so this prototype deliberately uses PiP.
final class PiPManager: NSObject {
    let displayView = SampleBufferDisplayView()

    /// Called on the main queue whenever PiP starts/stops/fails.
    var onStateChange: ((_ isActive: Bool, _ message: String) -> Void)?

    private var pipController: AVPictureInPictureController?
    private var currentImage: UIImage?
    private var frameTimer: DispatchSourceTimer?
    private var silentPlayer: AVAudioPlayer?
    private var timebase: CMTimebase?
    private var possibleObservation: NSKeyValueObservation?
    private var pendingStart = false
    private var startDeadline: Date?
    private var retryTimer: DispatchSourceTimer?

    var isActive: Bool {
        pipController?.isPictureInPictureActive ?? false
    }

    override init() {
        super.init()
        setupTimebase()
        setupController()
    }

    // MARK: - Public

    /// Update the image shown in the preview and (if running) in PiP.
    func update(image: UIImage) {
        currentImage = image
        // Clear queued frames from the previous image / a failed state
        // so the new image is not stuck behind stale timestamps.
        displayView.sampleBufferLayer.flush()
        // Keep feeding frames continuously, not just one frame: a single
        // frame expires after its duration, the layer goes idle, and
        // isPictureInPicturePossible stays false, so a later
        // startPictureInPicture() silently does nothing.
        enqueueFrame()
        startFrameTimer()
    }

    func start() {
        // Immediate feedback so a tap never looks like "no reaction".
        onStateChange?(false, "正在打开悬浮窗…")
        guard AVPictureInPictureController.isPictureInPictureSupported() else {
            onStateChange?(false, "这台手机不支持画中画悬浮窗")
            return
        }
        guard let pipController else {
            onStateChange?(false, "悬浮窗初始化失败，请重开 App 再试")
            return
        }
        guard currentImage != nil else {
            onStateChange?(false, "请先选择图片")
            return
        }
        if pipController.isPictureInPictureActive { return }
        activateAudioSession()
        // Flush any stale/failed frames, then feed fresh ones.
        if displayView.sampleBufferLayer.status == .failed {
            displayView.sampleBufferLayer.flush()
        }
        enqueueFrame()
        startFrameTimer()
        pipController.invalidatePlaybackState()

        // startPictureInPicture() is a silent no-op while
        // isPictureInPicturePossible is false, so wait/retry until the
        // system says PiP is possible (KVO + polling fallback), with a
        // timeout that reports diagnostics instead of doing nothing.
        pendingStart = true
        startDeadline = Date().addingTimeInterval(6)
        attemptStart()
        startRetryTimer()
    }

    /// Re-feed a frame after layout changes (layer bounds were zero
    /// when the first frame was enqueued, which can leave it black).
    func refreshFrame() {
        enqueueFrame()
    }

    private func attemptStart() {
        guard pendingStart, let pipController else { return }
        if pipController.isPictureInPictureActive {
            pendingStart = false
            stopRetryTimer()
            return
        }
        enqueueFrame()
        if pipController.isPictureInPicturePossible {
            pipController.startPictureInPicture()
        }
    }

    private func startRetryTimer() {
        stopRetryTimer()
        let timer = DispatchSource.makeTimerSource(queue: .main)
        timer.schedule(deadline: .now() + 0.5, repeating: 0.5)
        timer.setEventHandler { [weak self] in
            guard let self, self.pendingStart else { return }
            if let deadline = self.startDeadline, Date() > deadline {
                self.pendingStart = false
                self.stopRetryTimer()
                self.onStateChange?(false, self.diagnosticMessage())
                return
            }
            self.attemptStart()
        }
        timer.resume()
        retryTimer = timer
    }

    private func stopRetryTimer() {
        retryTimer?.cancel()
        retryTimer = nil
    }

    private func diagnosticMessage() -> String {
        let layer = displayView.sampleBufferLayer
        let possible = pipController?.isPictureInPicturePossible ?? false
        let layerState: String
        switch layer.status {
        case .unknown: layerState = "未收到画面"
        case .rendering: layerState = "画面正常"
        case .failed: layerState = "画面出错"
        @unknown default: layerState = "未知"
        }
        var message = "悬浮窗没打开：系统还没准备好（可打开=\(possible ? "是" : "否")，\(layerState)）"
        if let error = layer.error {
            message += "，错误：\(error.localizedDescription)"
        }
        message += "。请确认预览图能看见，再点一次开始；还不行就重开 App"
        return message
    }

    func stop() {
        pendingStart = false
        stopRetryTimer()
        pipController?.stopPictureInPicture()
        stopSilentAudio()
        // Keep the frame timer running so the preview stays live and PiP
        // remains possible for the next start.
        if currentImage != nil { startFrameTimer() }
    }

    // MARK: - Setup

    private func setupTimebase() {
        var created: CMTimebase?
        let status = CMTimebaseCreateWithSourceClock(
            allocator: kCFAllocatorDefault,
            sourceClock: CMClockGetHostTimeClock(),
            timebaseOut: &created
        )
        if status == noErr, let created {
            // Anchor the timebase at zero "now" so frame presentation
            // timestamps (taken from this timebase) line up with what
            // the layer expects; without an anchor frames can be
            // scheduled far in the future and never render.
            CMTimebaseSetAnchorTime(
                created,
                time: .zero,
                sourceTime: CMClockGetTime(CMClockGetHostTimeClock())
            )
            CMTimebaseSetRate(created, rate: 1.0)
            timebase = created
            displayView.sampleBufferLayer.controlTimebase = created
        }
    }

    private func setupController() {
        guard AVPictureInPictureController.isPictureInPictureSupported() else { return }
        let source = AVPictureInPictureController.ContentSource(
            sampleBufferDisplayLayer: displayView.sampleBufferLayer,
            playbackDelegate: self
        )
        let controller = AVPictureInPictureController(contentSource: source)
        controller.delegate = self
        // Live-style content: no seek bar / skip buttons.
        controller.requiresLinearPlayback = true
        controller.canStartPictureInPictureAutomaticallyFromInline = false
        pipController = controller
        // Start as soon as the system reports PiP is possible, if the
        // user already tapped 开始悬浮窗.
        possibleObservation = controller.observe(
            \.isPictureInPicturePossible, options: [.new]
        ) { [weak self] _, change in
            guard change.newValue == true else { return }
            DispatchQueue.main.async { self?.attemptStart() }
        }
    }

    // MARK: - Audio (keeps the app alive in the background for PiP)

    private func activateAudioSession() {
        let session = AVAudioSession.sharedInstance()
        do {
            // .playback + mixWithOthers: do not fight Kuaishou for the
            // microphone or interrupt its audio.
            try session.setCategory(.playback, mode: .moviePlayback, options: [.mixWithOthers])
            try session.setActive(true)
        } catch {
            // PiP may still work; surface nothing here, state callback
            // from the PiP delegate reports real failures.
        }
        startSilentAudio()
    }

    private func startSilentAudio() {
        guard silentPlayer == nil else { return }
        // 1 second of silence, looped. Combined with the `audio`
        // background mode this keeps frame feeding alive while the
        // user is in Kuaishou.
        let sampleRate = 8000
        var data = Data()
        let byteCount = sampleRate * 2 // 16-bit mono
        func appendLE32(_ value: UInt32) {
            var v = value.littleEndian
            withUnsafeBytes(of: &v) { data.append(contentsOf: $0) }
        }
        func appendLE16(_ value: UInt16) {
            var v = value.littleEndian
            withUnsafeBytes(of: &v) { data.append(contentsOf: $0) }
        }
        data.append(contentsOf: Array("RIFF".utf8))
        appendLE32(UInt32(36 + byteCount))
        data.append(contentsOf: Array("WAVEfmt ".utf8))
        appendLE32(16)                 // fmt chunk size
        appendLE16(1)                  // PCM
        appendLE16(1)                  // mono
        appendLE32(UInt32(sampleRate))
        appendLE32(UInt32(sampleRate * 2))
        appendLE16(2)                  // block align
        appendLE16(16)                 // bits per sample
        data.append(contentsOf: Array("data".utf8))
        appendLE32(UInt32(byteCount))
        data.append(Data(count: byteCount))

        silentPlayer = try? AVAudioPlayer(data: data)
        silentPlayer?.numberOfLoops = -1
        silentPlayer?.volume = 0
        silentPlayer?.play()
    }

    private func stopSilentAudio() {
        silentPlayer?.stop()
        silentPlayer = nil
        try? AVAudioSession.sharedInstance().setActive(
            false, options: [.notifyOthersOnDeactivation]
        )
    }

    // MARK: - Frame feeding

    private func startFrameTimer() {
        stopFrameTimer()
        let timer = DispatchSource.makeTimerSource(queue: .main)
        // A still image does not need 30 fps; 2 fps keeps the PiP
        // session clearly "playing" without wasting battery.
        timer.schedule(deadline: .now() + 0.5, repeating: 0.5)
        timer.setEventHandler { [weak self] in
            self?.enqueueFrame()
        }
        timer.resume()
        frameTimer = timer
    }

    private func stopFrameTimer() {
        frameTimer?.cancel()
        frameTimer = nil
    }

    private func enqueueFrame() {
        guard let image = currentImage,
              let pixelBuffer = Self.pixelBuffer(from: image) else { return }

        var formatDescription: CMVideoFormatDescription?
        let formatStatus = CMVideoFormatDescriptionCreateForImageBuffer(
            allocator: kCFAllocatorDefault,
            imageBuffer: pixelBuffer,
            formatDescriptionOut: &formatDescription
        )
        guard formatStatus == noErr, let formatDescription else { return }

        let now = timebase.map { CMTimebaseGetTime($0) }
            ?? CMClockGetTime(CMClockGetHostTimeClock())
        var timing = CMSampleTimingInfo(
            // Match the 2 fps feed; a longer duration than the feed
            // interval makes frames overlap and can stall the layer.
            duration: CMTime(value: 1, timescale: 2),
            presentationTimeStamp: now,
            decodeTimeStamp: .invalid
        )
        var sampleBuffer: CMSampleBuffer?
        let status = CMSampleBufferCreateReadyWithImageBuffer(
            allocator: kCFAllocatorDefault,
            imageBuffer: pixelBuffer,
            formatDescription: formatDescription,
            sampleTiming: &timing,
            sampleBufferOut: &sampleBuffer
        )
        guard status == noErr, let sampleBuffer else { return }

        // Show this frame right away instead of waiting for its PTS;
        // otherwise the layer may sit idle and PiP never becomes
        // possible.
        if let attachments = CMSampleBufferGetSampleAttachmentsArray(
            sampleBuffer, createIfNecessary: true
        ) as? [NSMutableDictionary], let first = attachments.first {
            first[kCMSampleAttachmentKey_DisplayImmediately] = true
        }

        let layer = displayView.sampleBufferLayer
        if layer.status == .failed {
            layer.flush()
        }
        layer.enqueue(sampleBuffer)
    }

    private static func pixelBuffer(from image: UIImage) -> CVPixelBuffer? {
        guard let cgImage = image.cgImage else { return nil }
        let width = cgImage.width
        let height = cgImage.height
        let attributes: [String: Any] = [
            kCVPixelBufferCGImageCompatibilityKey as String: true,
            kCVPixelBufferCGBitmapContextCompatibilityKey as String: true
        ]
        var pixelBuffer: CVPixelBuffer?
        let status = CVPixelBufferCreate(
            kCFAllocatorDefault, width, height,
            kCVPixelFormatType_32BGRA,
            attributes as CFDictionary,
            &pixelBuffer
        )
        guard status == noErr, let pixelBuffer else { return nil }

        CVPixelBufferLockBaseAddress(pixelBuffer, [])
        defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, []) }
        guard let context = CGContext(
            data: CVPixelBufferGetBaseAddress(pixelBuffer),
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: CVPixelBufferGetBytesPerRow(pixelBuffer),
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue
                | CGBitmapInfo.byteOrder32Little.rawValue
        ) else { return nil }

        // CGContext origin is bottom-left; flip so the image is upright.
        context.translateBy(x: 0, y: CGFloat(height))
        context.scaleBy(x: 1, y: -1)
        context.draw(cgImage, in: CGRect(x: 0, y: 0, width: width, height: height))
        return pixelBuffer
    }
}

// MARK: - AVPictureInPictureControllerDelegate

extension PiPManager: AVPictureInPictureControllerDelegate {
    func pictureInPictureControllerWillStartPictureInPicture(
        _ pictureInPictureController: AVPictureInPictureController
    ) {
        pendingStart = false
        stopRetryTimer()
        onStateChange?(true, "悬浮窗已打开，去快手开直播吧")
    }

    func pictureInPictureController(
        _ pictureInPictureController: AVPictureInPictureController,
        failedToStartPictureInPictureWithError error: Error
    ) {
        pendingStart = false
        stopRetryTimer()
        stopSilentAudio()
        onStateChange?(false, "悬浮窗打开失败：\(error.localizedDescription)，再点一次开始试试")
    }

    func pictureInPictureControllerDidStopPictureInPicture(
        _ pictureInPictureController: AVPictureInPictureController
    ) {
        pendingStart = false
        stopRetryTimer()
        stopSilentAudio()
        onStateChange?(false, "悬浮窗已关闭")
    }

    func pictureInPictureController(
        _ pictureInPictureController: AVPictureInPictureController,
        restoreUserInterfaceForPictureInPictureStopWithCompletionHandler completionHandler: @escaping (Bool) -> Void
    ) {
        completionHandler(true)
    }
}

// MARK: - AVPictureInPictureSampleBufferPlaybackDelegate

extension PiPManager: AVPictureInPictureSampleBufferPlaybackDelegate {
    func pictureInPictureController(
        _ pictureInPictureController: AVPictureInPictureController,
        setPlaying playing: Bool
    ) {
        // Still image: nothing to pause/resume. Keep feeding frames so
        // the window does not freeze on a stale frame.
        if playing { enqueueFrame() }
    }

    func pictureInPictureControllerTimeRangeForPlayback(
        _ pictureInPictureController: AVPictureInPictureController
    ) -> CMTimeRange {
        // Live stream semantics: no seekable range.
        CMTimeRange(start: .zero, duration: .positiveInfinity)
    }

    func pictureInPictureControllerIsPlaybackPaused(
        _ pictureInPictureController: AVPictureInPictureController
    ) -> Bool {
        false
    }

    func pictureInPictureController(
        _ pictureInPictureController: AVPictureInPictureController,
        didTransitionToRenderSize newRenderSize: CMVideoDimensions
    ) {
        enqueueFrame()
    }

    func pictureInPictureController(
        _ pictureInPictureController: AVPictureInPictureController,
        skipByInterval skipInterval: CMTime,
        completion completionHandler: @escaping () -> Void
    ) {
        completionHandler()
    }

    func pictureInPictureController(
        _ pictureInPictureController: AVPictureInPictureController,
        invalidatePlaybackState completionHandler: @escaping () -> Void
    ) {
        completionHandler()
    }
}
