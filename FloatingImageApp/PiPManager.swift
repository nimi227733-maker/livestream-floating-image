import AVFoundation
import AVKit
import CoreMedia
import UIKit

/// View whose backing layer is an AVPlayerLayer. This layer is both the
/// in-app preview and the Picture-in-Picture source.
final class PlayerLayerView: UIView {
    override class var layerClass: AnyClass {
        AVPlayerLayer.self
    }

    var playerLayer: AVPlayerLayer {
        layer as! AVPlayerLayer
    }

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .black
        playerLayer.videoGravity = .resizeAspect
        playerLayer.backgroundColor = UIColor.black.cgColor
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }
}

/// Owns Picture-in-Picture via the AVPlayerLayer route.
///
/// v1/v2 fed an AVSampleBufferDisplayLayer directly; on the user's
/// iOS 15 device `isPictureInPicturePossible` never became true even
/// though the layer reported `.rendering`, so PiP silently never
/// started. The reliable route is a real (looping) video file played
/// by AVPlayer: render the chosen image to a short MP4 with a silent
/// audio track, loop it muted in an AVPlayerLayer, and hand that
/// layer to AVPictureInPictureController.
final class PiPManager: NSObject {
    let playerView = PlayerLayerView()

    /// Called on the main queue whenever PiP starts/stops/fails.
    var onStateChange: ((_ isActive: Bool, _ message: String) -> Void)?

    private let player = AVQueuePlayer()
    private var playerLooper: AVPlayerLooper?
    private var pipController: AVPictureInPictureController?
    private var possibleObservation: NSKeyValueObservation?
    private var itemStatusObservation: NSKeyValueObservation?

    private var currentImage: UIImage?
    private var currentVideoURL: URL?
    private var generation = 0
    private var isGenerating = false
    private var debounceWorkItem: DispatchWorkItem?

    private var pendingStart = false
    private var startDeadline: Date?
    private var retryTimer: DispatchSourceTimer?

    private let writerQueue = DispatchQueue(
        label: "dev.floatingimage.videowriter", qos: .userInitiated
    )

    var isActive: Bool {
        pipController?.isPictureInPictureActive ?? false
    }

    override init() {
        super.init()
        player.isMuted = false
        player.volume = 0
        player.actionAtItemEnd = .none
        playerView.playerLayer.player = player
        setupController()
    }

    // MARK: - Public

    /// Regenerate the looping video for a new image / new settings.
    /// Debounced: dragging the opacity slider fires many updates.
    func update(image: UIImage) {
        currentImage = image
        generation += 1
        let token = generation
        debounceWorkItem?.cancel()
        let work = DispatchWorkItem { [weak self] in
            self?.generateVideo(image: image, token: token)
        }
        debounceWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4, execute: work)
    }

    func start() {
        onStateChange?(false, "正在打开悬浮窗…")
        guard AVPictureInPictureController.isPictureInPictureSupported() else {
            onStateChange?(false, "这台手机不支持画中画悬浮窗")
            return
        }
        guard pipController != nil else {
            onStateChange?(false, "悬浮窗初始化失败，请重开 App 再试")
            return
        }
        guard currentImage != nil else {
            onStateChange?(false, "请先选择图片")
            return
        }
        if isActive { return }
        activateAudioSession()
        player.play()
        // startPictureInPicture() is a silent no-op while
        // isPictureInPicturePossible is false, so wait/retry until the
        // system says PiP is possible (KVO + polling), with a timeout
        // diagnostic instead of doing nothing.
        pendingStart = true
        startDeadline = Date().addingTimeInterval(8)
        attemptStart()
        startRetryTimer()
    }

    func stop() {
        pendingStart = false
        stopRetryTimer()
        pipController?.stopPictureInPicture()
        // Keep the preview video playing so PiP stays possible for the
        // next start.
        player.play()
    }

    // MARK: - Setup

    private func setupController() {
        guard AVPictureInPictureController.isPictureInPictureSupported() else { return }
        guard let controller = AVPictureInPictureController(
            playerLayer: playerView.playerLayer
        ) else { return }
        controller.delegate = self
        controller.requiresLinearPlayback = true
        controller.canStartPictureInPictureAutomaticallyFromInline = false
        pipController = controller
        possibleObservation = controller.observe(
            \.isPictureInPicturePossible, options: [.new]
        ) { [weak self] _, change in
            guard change.newValue == true else { return }
            DispatchQueue.main.async { self?.attemptStart() }
        }
    }

    private func activateAudioSession() {
        let session = AVAudioSession.sharedInstance()
        do {
            // .playback + mixWithOthers: do not fight Kuaishou for the
            // microphone or interrupt its audio.
            try session.setCategory(
                .playback, mode: .moviePlayback, options: [.mixWithOthers]
            )
            try session.setActive(true)
        } catch {
            // PiP may still work; delegate/diagnostic reports failures.
        }
    }

    // MARK: - Start retry / diagnostics

    private func attemptStart() {
        guard pendingStart, let pipController else { return }
        if pipController.isPictureInPictureActive {
            pendingStart = false
            stopRetryTimer()
            return
        }
        if player.rate == 0 {
            activateAudioSession()
            player.play()
        }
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
        let possible = pipController?.isPictureInPicturePossible ?? false
        let itemState: String
        switch player.currentItem?.status {
        case .readyToPlay: itemState = "视频正常"
        case .failed: itemState = "视频出错"
        case .unknown, .none: itemState = "视频未就绪"
        @unknown default: itemState = "视频未知"
        }
        var message = "悬浮窗没打开：系统还没准备好（可打开=\(possible ? "是" : "否")，\(itemState)，播放=\(player.rate > 0 ? "是" : "否")）"
        if let error = player.currentItem?.error {
            message += "，错误：\(error.localizedDescription)"
        }
        message += "。请确认预览图能看见，再点一次开始；还不行就重开 App"
        return message
    }

    // MARK: - Video generation

    private func generateVideo(image: UIImage, token: Int) {
        isGenerating = true
        writerQueue.async { [weak self] in
            let url = Self.writeLoopingVideo(image: image)
            DispatchQueue.main.async {
                guard let self else { return }
                self.isGenerating = false
                // A newer image/settings arrived while writing.
                guard token == self.generation else {
                    if let url { try? FileManager.default.removeItem(at: url) }
                    return
                }
                guard let url else {
                    self.onStateChange?(false, "图片处理失败，请换一张图片再试")
                    return
                }
                self.installVideo(url: url)
            }
        }
    }

    private func installVideo(url: URL) {
        let oldURL = currentVideoURL
        currentVideoURL = url
        activateAudioSession()

        let item = AVPlayerItem(url: url)
        itemStatusObservation?.invalidate()
        itemStatusObservation = item.observe(\.status, options: [.new]) {
            [weak self] _, change in
            guard change.newValue == .readyToPlay else { return }
            DispatchQueue.main.async {
                self?.player.play()
                self?.attemptStart()
            }
        }

        playerLooper?.disableLooping()
        playerLooper = nil
        player.removeAllItems()
        playerLooper = AVPlayerLooper(player: player, templateItem: item)
        player.play()

        if let oldURL, oldURL != url {
            // Delete after the player has moved on to the new file.
            DispatchQueue.main.asyncAfter(deadline: .now() + 2) {
                try? FileManager.default.removeItem(at: oldURL)
            }
        }
        attemptStart()
    }

    /// Render the still image to a 3-second H.264 MP4 with a silent
    /// audio track (a normal video file is what makes PiP possible).
    /// Returns nil on failure. Runs on `writerQueue`.
    private static func writeLoopingVideo(image: UIImage) -> URL? {
        guard let cgImage = image.cgImage else { return nil }
        // Cap resolution; even dimensions for H.264.
        let maxDimension = 1280
        var width = cgImage.width
        var height = cgImage.height
        let longest = max(width, height)
        if longest > maxDimension {
            let scale = Double(maxDimension) / Double(longest)
            width = Int((Double(width) * scale).rounded())
            height = Int((Double(height) * scale).rounded())
        }
        width = max(2, width - width % 2)
        height = max(2, height - height % 2)

        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("floating-\(UUID().uuidString).mp4")
        guard let writer = try? AVAssetWriter(
            outputURL: url, fileType: .mp4
        ) else { return nil }

        let videoSettings: [String: Any] = [
            AVVideoCodecKey: AVVideoCodecType.h264,
            AVVideoWidthKey: width,
            AVVideoHeightKey: height,
            AVVideoCompressionPropertiesKey: [
                AVVideoAverageBitRateKey: 2_000_000,
                AVVideoMaxKeyFrameIntervalKey: 30
            ]
        ]
        let videoInput = AVAssetWriterInput(
            mediaType: .video, outputSettings: videoSettings
        )
        videoInput.expectsMediaDataInRealTime = false
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(
            assetWriterInput: videoInput,
            sourcePixelBufferAttributes: [
                kCVPixelBufferPixelFormatTypeKey as String:
                    kCVPixelFormatType_32BGRA,
                kCVPixelBufferWidthKey as String: width,
                kCVPixelBufferHeightKey as String: height
            ]
        )
        guard writer.canAdd(videoInput) else { return nil }
        writer.add(videoInput)

        // Silent audio track so the file behaves like a normal video.
        let audioInput = AVAssetWriterInput(
            mediaType: .audio,
            outputSettings: [
                AVFormatIDKey: kAudioFormatMPEG4AAC,
                AVSampleRateKey: 44100,
                AVNumberOfChannelsKey: 1,
                AVEncoderBitRateKey: 64000
            ]
        )
        audioInput.expectsMediaDataInRealTime = false
        let hasAudio = writer.canAdd(audioInput)
        if hasAudio { writer.add(audioInput) }

        guard writer.startWriting() else { return nil }
        writer.startSession(atSourceTime: .zero)

        guard let pixelBuffer = pixelBuffer(
            from: cgImage, width: width, height: height
        ) else {
            writer.cancelWriting()
            return nil
        }

        let fps: Int32 = 10
        let frameCount = 30  // 3 seconds
        for frame in 0..<frameCount {
            while !videoInput.isReadyForMoreMediaData {
                if writer.status == .failed || writer.status == .cancelled {
                    return nil
                }
                Thread.sleep(forTimeInterval: 0.01)
            }
            let pts = CMTime(value: CMTimeValue(frame), timescale: fps)
            if !adaptor.append(pixelBuffer, withPresentationTime: pts) {
                writer.cancelWriting()
                return nil
            }
        }
        videoInput.markAsFinished()

        if hasAudio {
            appendSilentAudio(to: audioInput, seconds: 3)
            audioInput.markAsFinished()
        }

        let semaphore = DispatchSemaphore(value: 0)
        writer.finishWriting { semaphore.signal() }
        semaphore.wait()
        guard writer.status == .completed else {
            try? FileManager.default.removeItem(at: url)
            return nil
        }
        return url
    }

    private static func appendSilentAudio(
        to input: AVAssetWriterInput, seconds: Int
    ) {
        let sampleRate = 44100
        var asbd = AudioStreamBasicDescription(
            mSampleRate: Double(sampleRate),
            mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsSignedInteger
                | kAudioFormatFlagIsPacked,
            mBytesPerPacket: 2,
            mFramesPerPacket: 1,
            mBytesPerFrame: 2,
            mChannelsPerFrame: 1,
            mBitsPerChannel: 16,
            mReserved: 0
        )
        var formatDescription: CMAudioFormatDescription?
        guard CMAudioFormatDescriptionCreate(
            allocator: kCFAllocatorDefault,
            asbd: &asbd,
            layoutSize: 0,
            layout: nil,
            magicCookieSize: 0,
            magicCookie: nil,
            extensions: nil,
            formatDescriptionOut: &formatDescription
        ) == noErr, let formatDescription else { return }

        // Append in 0.5-second silent chunks.
        let chunkFrames = sampleRate / 2
        let chunkCount = seconds * 2
        for chunk in 0..<chunkCount {
            while !input.isReadyForMoreMediaData {
                Thread.sleep(forTimeInterval: 0.01)
            }
            var blockBuffer: CMBlockBuffer?
            let byteCount = chunkFrames * 2
            guard CMBlockBufferCreateWithMemoryBlock(
                allocator: kCFAllocatorDefault,
                memoryBlock: nil,
                blockLength: byteCount,
                blockAllocator: kCFAllocatorDefault,
                customBlockSource: nil,
                offsetToData: 0,
                dataLength: byteCount,
                flags: 0,
                blockBufferOut: &blockBuffer
            ) == noErr, let blockBuffer else { return }
            // Zero-fill = silence.
            CMBlockBufferFillDataBytes(
                with: 0, blockBuffer: blockBuffer,
                offsetIntoDestination: 0, dataLength: byteCount
            )
            var sampleBuffer: CMSampleBuffer?
            let pts = CMTime(
                value: CMTimeValue(chunk * chunkFrames),
                timescale: CMTimeScale(sampleRate)
            )
            guard CMSampleBufferCreateReady(
                allocator: kCFAllocatorDefault,
                dataBuffer: blockBuffer,
                formatDescription: formatDescription,
                sampleCount: chunkFrames,
                sampleTimingEntryCount: 1,
                sampleTimingArray: [
                    CMSampleTimingInfo(
                        duration: CMTime(value: 1, timescale: CMTimeScale(sampleRate)),
                        presentationTimeStamp: pts,
                        decodeTimeStamp: .invalid
                    )
                ],
                sampleSizeEntryCount: 1,
                sampleSizeArray: [2],
                sampleBufferOut: &sampleBuffer
            ) == noErr, let sampleBuffer else { return }
            if !input.append(sampleBuffer) { return }
        }
    }

    private static func pixelBuffer(
        from cgImage: CGImage, width: Int, height: Int
    ) -> CVPixelBuffer? {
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

        context.translateBy(x: 0, y: CGFloat(height))
        context.scaleBy(x: 1, y: -1)
        context.draw(
            cgImage, in: CGRect(x: 0, y: 0, width: width, height: height)
        )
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
        onStateChange?(
            false,
            "悬浮窗打开失败：\(error.localizedDescription)，再点一次开始试试"
        )
    }

    func pictureInPictureControllerDidStopPictureInPicture(
        _ pictureInPictureController: AVPictureInPictureController
    ) {
        pendingStart = false
        stopRetryTimer()
        onStateChange?(false, "悬浮窗已关闭")
        player.play()
    }

    func pictureInPictureController(
        _ pictureInPictureController: AVPictureInPictureController,
        restoreUserInterfaceForPictureInPictureStopWithCompletionHandler
            completionHandler: @escaping (Bool) -> Void
    ) {
        completionHandler(true)
    }
}
