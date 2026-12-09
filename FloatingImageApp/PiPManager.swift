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
        enqueueFrame()
    }

    func start() {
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
        activateAudioSession()
        enqueueFrame()
        startFrameTimer()
        // Give the layer a beat to receive the first frame before PiP
        // takes over the view; starting immediately can show black.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in
            guard let self, !pipController.isPictureInPictureActive else { return }
            pipController.startPictureInPicture()
        }
    }

    func stop() {
        pipController?.stopPictureInPicture()
        stopFrameTimer()
        stopSilentAudio()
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
            duration: CMTime(seconds: 1, preferredTimescale: 600),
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
        onStateChange?(true, "悬浮窗已打开，去快手开直播吧")
    }

    func pictureInPictureController(
        _ pictureInPictureController: AVPictureInPictureController,
        failedToStartPictureInPictureWithError error: Error
    ) {
        stopFrameTimer()
        stopSilentAudio()
        onStateChange?(false, "悬浮窗打开失败：\(error.localizedDescription)")
    }

    func pictureInPictureControllerDidStopPictureInPicture(
        _ pictureInPictureController: AVPictureInPictureController
    ) {
        stopFrameTimer()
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
