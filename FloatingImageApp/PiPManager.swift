import AVFoundation
import AVKit
import CoreMedia
import UIKit

/// View whose backing layer is the sample-buffer display layer fed
/// to Picture in Picture. The preview the user sees is exactly the
/// PiP source, ticking clock included.
final class SampleBufferView: UIView {
    override class var layerClass: AnyClass { AVSampleBufferDisplayLayer.self }
    var displayLayer: AVSampleBufferDisplayLayer { layer as! AVSampleBufferDisplayLayer }
    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .white
        displayLayer.videoGravity = .resizeAspect
        displayLayer.backgroundColor = UIColor.white.cgColor
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    override var intrinsicContentSize: CGSize {
        CGSize(width: UIView.noIntrinsicMetric, height: UIView.noIntrinsicMetric)
    }
}

/// v14: live Beijing clock in the floating window.
/// A bundled MP4 (v11) cannot show the current time, so frames are
/// rendered on the fly (banner + HH:mm:ss, Asia/Shanghai) and fed to
/// an AVSampleBufferDisplayLayer at 1 fps. PiP uses the iOS 15
/// sample-buffer content source. UIBackgroundModes=audio (the v11
/// fix, kept in project.yml) plus a silent looping audio player keep
/// the process alive in the background so the clock keeps ticking
/// while Kuaishou is in front.
final class PiPManager: NSObject {
    let previewView = SampleBufferView()
    var onStateChange: ((_ isActive: Bool, _ message: String) -> Void)?
    var onDiagnostics: ((_ text: String) -> Void)?

    private var pipController: AVPictureInPictureController?
    private var possibleObservation: NSKeyValueObservation?
    private(set) var isPiPActive = false
    var isActive: Bool { isPiPActive || (pipController?.isPictureInPictureActive ?? false) }

    private var bannerImage: UIImage?
    private var frameTimer: DispatchSourceTimer?
    private var silentPlayer: AVAudioPlayer?
    private var pendingStart = false
    private var pixelBufferPool: CVPixelBufferPool?
    private var cachedPixelBuffer: CVPixelBuffer?
    private var cachedSecond = -1
    private var lastPTS = CMTime.negativeInfinity
    private var enqueuedCount = 0
    private var startDeadline: Date?

    private static let canvasSize = CGSize(width: 1280, height: 720)
    private lazy var timeFormatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "zh_CN")
        f.timeZone = TimeZone(identifier: "Asia/Shanghai")
        f.dateFormat = "HH:mm:ss"
        return f
    }()
    private lazy var dateFormatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "zh_CN")
        f.timeZone = TimeZone(identifier: "Asia/Shanghai")
        f.dateFormat = "yyyy-MM-dd"
        return f
    }()

    override init() {
        super.init()
        bannerImage = UIImage(named: "banner")
        setupTimebase()
        activateAudioSession()
        startSilentAudio()
        startFrameTimer()
        enqueueFrame(force: true)
    }

    // MARK: - Public

    func setImage(_ image: UIImage) {
        bannerImage = image
        cachedPixelBuffer = nil; cachedSecond = -1
        enqueueFrame(force: true)
    }

    /// Call once previewView is in the window (viewDidAppear).
    func attachToWindow() {
        setupControllerIfNeeded()
        enqueueFrame(force: true)
    }

    func start() {
        guard AVPictureInPictureController.isPictureInPictureSupported() else {
            onStateChange?(false, "这台手机不支持画中画悬浮窗"); return
        }
        activateAudioSession()
        startSilentAudio()
        enqueueFrame(force: true)
        if previewView.window != nil {
            if pipController == nil {
                setupControllerIfNeeded()
            } else if !isActive, pipController?.isPictureInPicturePossible == false {
                setupControllerIfNeeded(forceRecreate: true)
            }
        }
        guard pipController != nil else {
            onStateChange?(false, "悬浮窗初始化失败，请重开 App 再试"); return
        }
        if isActive { return }
        pendingStart = true
        startDeadline = Date().addingTimeInterval(10)
        onStateChange?(false, "正在打开悬浮窗…")
        attemptStart()
    }

    func stop() {
        pendingStart = false
        pipController?.stopPictureInPicture()
    }

    // MARK: - PiP controller

    private func setupControllerIfNeeded(forceRecreate: Bool = false) {
        guard AVPictureInPictureController.isPictureInPictureSupported(),
              previewView.window != nil
        else { return }
        if pipController != nil, !forceRecreate { return }
        if isActive { return }
        possibleObservation?.invalidate()
        possibleObservation = nil
        pipController?.delegate = nil
        pipController = nil
        let source = AVPictureInPictureController.ContentSource(
            sampleBufferDisplayLayer: previewView.displayLayer,
            playbackDelegate: self
        )
        let controller = AVPictureInPictureController(contentSource: source)
        controller.delegate = self
        controller.requiresLinearPlayback = true
        controller.canStartPictureInPictureAutomaticallyFromInline = true
        pipController = controller
        possibleObservation = controller.observe(\.isPictureInPicturePossible, options: [.new]) { [weak self] _, change in
            guard change.newValue == true else { return }
            DispatchQueue.main.async { self?.attemptStart() }
        }
    }

    private func attemptStart() {
        guard pendingStart, let pipController else { return }
        if pipController.isPictureInPictureActive {
            pendingStart = false; return
        }
        if pipController.isPictureInPicturePossible {
            pipController.startPictureInPicture()
        } else if let deadline = startDeadline, Date() > deadline {
            pendingStart = false
            onStateChange?(false, "悬浮窗没打开（可打开=否）。请重开 App 再试一次")
        }
    }

    // MARK: - Frame feeding

    private func setupTimebase() {
        var timebase: CMTimebase?
        let status = CMTimebaseCreateWithMasterClock(
            allocator: kCFAllocatorDefault,
            masterClock: CMClockGetHostTimeClock(),
            timebaseOut: &timebase
        )
        guard status == noErr, let timebase else { return }
        let hostTime = CMClockGetTime(CMClockGetHostTimeClock())
        CMTimebaseSetRateAndAnchorTime(timebase, rate: 1.0,
                                       anchorTime: hostTime,
                                       immediateSourceTime: hostTime)
        previewView.displayLayer.controlTimebase = timebase
        lastPTS = .negativeInfinity
    }

    private func startFrameTimer() {
        frameTimer?.cancel()
        let timer = DispatchSource.makeTimerSource(queue: .main)
        timer.schedule(deadline: .now() + 0.1, repeating: 0.25, leeway: .milliseconds(30))
        timer.setEventHandler { [weak self] in
            guard let self else { return }
            self.enqueueFrame(force: false)
            if self.pendingStart { self.attemptStart() }
        }
        timer.resume()
        frameTimer = timer
    }

    private func enqueueFrame(force: Bool) {
        let now = Date()
        let second = Int(now.timeIntervalSince1970)
        let layer = previewView.displayLayer
        layer.preventsDisplaySleepDuringVideoPlayback = true
        if layer.status == .failed {
            layer.flushAndRemoveImage()
            setupTimebase()
            cachedPixelBuffer = nil; cachedSecond = -1
        }
        // Re-render only when the second changes; re-enqueue the cached
        // buffer at 4 fps so the PiP render server always has a fresh
        // sample (a single 1 fps sample can leave PiP black/stale).
        if force || second != cachedSecond || cachedPixelBuffer == nil {
            guard let image = renderFrame(at: now),
                  let pb = makePixelBuffer(from: image) else { return }
            cachedPixelBuffer = pb
            cachedSecond = second
        }
        guard let pixelBuffer = cachedPixelBuffer else { return }

        var formatDescription: CMVideoFormatDescription?
        let fdStatus = CMVideoFormatDescriptionCreateForImageBuffer(
            allocator: kCFAllocatorDefault,
            imageBuffer: pixelBuffer,
            formatDescriptionOut: &formatDescription
        )
        guard fdStatus == noErr, let formatDescription else { return }

        // PTS from the layer's own timebase, strictly increasing.
        var pts: CMTime
        if let tb = layer.controlTimebase {
            pts = CMTimebaseGetTime(tb)
        } else {
            pts = CMClockGetTime(CMClockGetHostTimeClock())
        }
        if !pts.isValid || pts <= lastPTS {
            pts = lastPTS.isValid && lastPTS != .negativeInfinity
                ? CMTimeAdd(lastPTS, CMTime(value: 1, timescale: 4))
                : CMClockGetTime(CMClockGetHostTimeClock())
        }
        lastPTS = pts
        var timing = CMSampleTimingInfo(
            duration: CMTime(value: 1, timescale: 4),
            presentationTimeStamp: pts,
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
        if let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: true),
           CFArrayGetCount(attachments) > 0 {
            let dict = unsafeBitCast(CFArrayGetValueAtIndex(attachments, 0), to: CFMutableDictionary.self)
            CFDictionarySetValue(
                dict,
                Unmanaged.passUnretained(kCMSampleAttachmentKey_DisplayImmediately).toOpaque(),
                Unmanaged.passUnretained(kCFBooleanTrue).toOpaque()
            )
        }
        layer.enqueue(sampleBuffer)
        enqueuedCount += 1
        if enqueuedCount % 4 == 0 {
            let st = layer.status == .rendering ? "rendering"
                : layer.status == .failed ? "failed:\(layer.error?.localizedDescription ?? "?")" : "unknown"
            onDiagnostics?("诊断 v14：已喂帧 \(enqueuedCount)，层状态 \(st)，可打开=\(pipController?.isPictureInPicturePossible == true ? "是" : "否")")
        }
    }

    /// 1280x720 white canvas: banner on top, big Beijing time below.
    private func renderFrame(at date: Date) -> UIImage? {
        let size = Self.canvasSize
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = true
        let renderer = UIGraphicsImageRenderer(size: size, format: format)
        return renderer.image { context in
            UIColor.white.setFill()
            context.fill(CGRect(origin: .zero, size: size))

            if let bannerImage {
                let box = CGRect(x: 40, y: 30, width: size.width - 80, height: 400)
                let scale = min(box.width / bannerImage.size.width,
                                box.height / bannerImage.size.height)
                let w = bannerImage.size.width * scale
                let h = bannerImage.size.height * scale
                bannerImage.draw(in: CGRect(
                    x: (size.width - w) / 2, y: box.minY + (box.height - h) / 2,
                    width: w, height: h))
            }

            let timeText = timeFormatter.string(from: date)
            let timeAttrs: [NSAttributedString.Key: Any] = [
                .font: UIFont.monospacedDigitSystemFont(ofSize: 130, weight: .bold),
                .foregroundColor: UIColor.black
            ]
            let timeSize = (timeText as NSString).size(withAttributes: timeAttrs)
            (timeText as NSString).draw(
                at: CGPoint(x: (size.width - timeSize.width) / 2, y: 450),
                withAttributes: timeAttrs)

            let weekdays = ["星期日", "星期一", "星期二", "星期三", "星期四", "星期五", "星期六"]
            var calendar = Calendar(identifier: .gregorian)
            calendar.timeZone = TimeZone(identifier: "Asia/Shanghai")!
            let weekday = weekdays[calendar.component(.weekday, from: date) - 1]
            let dateText = "北京时间 \(dateFormatter.string(from: date)) \(weekday)"
            let dateAttrs: [NSAttributedString.Key: Any] = [
                .font: UIFont.systemFont(ofSize: 46, weight: .medium),
                .foregroundColor: UIColor.darkGray
            ]
            let dateSize = (dateText as NSString).size(withAttributes: dateAttrs)
            (dateText as NSString).draw(
                at: CGPoint(x: (size.width - dateSize.width) / 2, y: 610),
                withAttributes: dateAttrs)
        }
    }

    /// IOSurface-backed BGRA buffer from a pool. CRITICAL for PiP:
    /// the PiP window is rendered by a system process, so a plain
    /// heap pixel buffer cannot be shared and PiP shows black
    /// (the v12 bug). kCVPixelBufferIOSurfacePropertiesKey fixes it.
    private func makePixelBuffer(from image: UIImage) -> CVPixelBuffer? {
        guard let cgImage = image.cgImage else { return nil }
        let width = Int(Self.canvasSize.width)
        let height = Int(Self.canvasSize.height)
        if pixelBufferPool == nil {
            let poolAttrs: [String: Any] = [
                kCVPixelBufferPoolMinimumBufferCountKey as String: 4
            ]
            let bufferAttrs: [String: Any] = [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
                kCVPixelBufferWidthKey as String: width,
                kCVPixelBufferHeightKey as String: height,
                kCVPixelBufferIOSurfacePropertiesKey as String: [String: Any](),
                kCVPixelBufferMetalCompatibilityKey as String: true,
                kCVPixelBufferCGImageCompatibilityKey as String: true,
                kCVPixelBufferCGBitmapContextCompatibilityKey as String: true
            ]
            var pool: CVPixelBufferPool?
            guard CVPixelBufferPoolCreate(
                kCFAllocatorDefault, poolAttrs as CFDictionary,
                bufferAttrs as CFDictionary, &pool) == kCVReturnSuccess
            else { return nil }
            pixelBufferPool = pool
        }
        var pixelBuffer: CVPixelBuffer?
        guard let pool = pixelBufferPool,
              CVPixelBufferPoolCreatePixelBuffer(
                kCFAllocatorDefault, pool, &pixelBuffer) == kCVReturnSuccess,
              let pixelBuffer else { return nil }

        CVBufferSetAttachment(pixelBuffer, kCVImageBufferColorPrimariesKey,
                              kCVImageBufferColorPrimaries_ITU_R_709_2, .shouldPropagate)
        CVBufferSetAttachment(pixelBuffer, kCVImageBufferTransferFunctionKey,
                              kCVImageBufferTransferFunction_ITU_R_709_2, .shouldPropagate)
        CVBufferSetAttachment(pixelBuffer, kCVImageBufferYCbCrMatrixKey,
                              kCVImageBufferYCbCrMatrix_ITU_R_709_2, .shouldPropagate)

        CVPixelBufferLockBaseAddress(pixelBuffer, [])
        defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, []) }
        guard let context = CGContext(
            data: CVPixelBufferGetBaseAddress(pixelBuffer),
            width: width, height: height,
            bitsPerComponent: 8,
            bytesPerRow: CVPixelBufferGetBytesPerRow(pixelBuffer),
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue
                | CGBitmapInfo.byteOrder32Little.rawValue
        ) else { return nil }
        context.setFillColor(UIColor.white.cgColor)
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        context.draw(cgImage, in: CGRect(x: 0, y: 0, width: width, height: height))
        return pixelBuffer
    }

    // MARK: - Silent audio keepalive

    private func activateAudioSession() {
        let session = AVAudioSession.sharedInstance()
        try? session.setCategory(.playback, mode: .default, options: [.mixWithOthers])
        try? session.setActive(true)
    }

    private func startSilentAudio() {
        if let silentPlayer, silentPlayer.isPlaying { return }
        // 1 second of 8 kHz 16-bit mono silence as an in-memory WAV.
        var data = Data()
        let sampleRate: UInt32 = 8000
        let byteCount: UInt32 = sampleRate * 2
        func append32(_ v: UInt32) { var x = v.littleEndian; data.append(Data(bytes: &x, count: 4)) }
        func append16(_ v: UInt16) { var x = v.littleEndian; data.append(Data(bytes: &x, count: 2)) }
        data.append("RIFF".data(using: .ascii)!); append32(36 + byteCount)
        data.append("WAVEfmt ".data(using: .ascii)!); append32(16); append16(1); append16(1)
        append32(sampleRate); append32(sampleRate * 2); append16(2); append16(16)
        data.append("data".data(using: .ascii)!); append32(byteCount)
        data.append(Data(count: Int(byteCount)))
        silentPlayer = try? AVAudioPlayer(data: data)
        silentPlayer?.numberOfLoops = -1
        silentPlayer?.volume = 0.01
        silentPlayer?.play()
    }
}

// MARK: - AVPictureInPictureControllerDelegate

extension PiPManager: AVPictureInPictureControllerDelegate {
    func pictureInPictureControllerWillStartPictureInPicture(
        _ pictureInPictureController: AVPictureInPictureController
    ) {
        isPiPActive = true
        pendingStart = false
        onStateChange?(true, "悬浮窗已打开，时间每秒更新。去快手开直播吧")
    }

    func pictureInPictureController(
        _ pictureInPictureController: AVPictureInPictureController,
        failedToStartPictureInPictureWithError error: Error
    ) {
        isPiPActive = false
        pendingStart = false
        onStateChange?(false, "悬浮窗打开失败：\(error.localizedDescription)，再点一次开始试试")
    }

    func pictureInPictureControllerDidStopPictureInPicture(
        _ pictureInPictureController: AVPictureInPictureController
    ) {
        isPiPActive = false
        pendingStart = false
        onStateChange?(false, "悬浮窗已关闭")
    }

    func pictureInPictureController(
        _ pictureInPictureController: AVPictureInPictureController,
        restoreUserInterfaceForPictureInPictureStopWithCompletionHandler
            completionHandler: @escaping (Bool) -> Void
    ) {
        completionHandler(true)
    }
}

// MARK: - AVPictureInPictureSampleBufferPlaybackDelegate

extension PiPManager: AVPictureInPictureSampleBufferPlaybackDelegate {
    func pictureInPictureControllerTimeRangeForPlayback(
        _ pictureInPictureController: AVPictureInPictureController
    ) -> CMTimeRange {
        // Live stream: no seekable range.
        CMTimeRange(start: .negativeInfinity, duration: .positiveInfinity)
    }

    func pictureInPictureControllerIsPlaybackPaused(
        _ pictureInPictureController: AVPictureInPictureController
    ) -> Bool { false }

    func pictureInPictureController(
        _ pictureInPictureController: AVPictureInPictureController,
        didTransitionToRenderSize newRenderSize: CMVideoDimensions
    ) {}

    func pictureInPictureController(
        _ pictureInPictureController: AVPictureInPictureController,
        setPlaying playing: Bool
    ) {}

    func pictureInPictureController(
        _ pictureInPictureController: AVPictureInPictureController,
        skipByInterval skipInterval: CMTime,
        completion completionHandler: @escaping () -> Void
    ) { completionHandler() }
}
