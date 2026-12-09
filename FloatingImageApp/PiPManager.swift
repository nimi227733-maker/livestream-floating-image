import AVFoundation
import AVKit
import CoreMedia
import UIKit

final class PlayerLayerView: UIView {
    override class var layerClass: AnyClass { AVPlayerLayer.self }
    var playerLayer: AVPlayerLayer { layer as! AVPlayerLayer }
    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .black
        playerLayer.videoGravity = .resizeAspect
        playerLayer.backgroundColor = UIColor.black.cgColor
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    override var intrinsicContentSize: CGSize {
        CGSize(width: UIView.noIntrinsicMetric, height: UIView.noIntrinsicMetric)
    }
    // No layoutSubviews layer-frame setting: this is the view's
    // backing layer, UIKit manages its frame from the view frame.
}

/// v4: AVPlayerLayer PiP, but with a much simpler writer.
/// v3 bugs fixed here:
///  - pixel buffers now come from the adaptor's own pool (appending a
///    foreign, reused CVPixelBuffer can silently produce an invalid file)
///  - no silent-audio track (its append loop could stall the writer so
///    the file never finished and the item stayed .unknown)
///  - writer errors and file size are checked and surfaced in Chinese
///  - single AVPlayer (no AVPlayerLooper copies) so item status /
///    isReadyForDisplay observations refer to the item actually playing
final class PiPManager: NSObject {
    let playerView = PlayerLayerView()
    var onStateChange: ((_ isActive: Bool, _ message: String) -> Void)?
    /// true when the video preview is actually displaying frames.
    var onPreviewReady: ((Bool) -> Void)?
    /// Fired when item readyToPlay so UI can remove covering preview.
    var onItemReady: (() -> Void)?

    let player = AVPlayer()
    private(set) var isPiPActive = false
    private weak var presentedPlayerViewController: AVPlayerViewController?
    private var pipController: AVPictureInPictureController?
    private var possibleObservation: NSKeyValueObservation?
    private var itemStatusObservation: NSKeyValueObservation?
    private var readyObservation: NSKeyValueObservation?
    private var endObserver: NSObjectProtocol?

    private var currentImage: UIImage?
    private var currentVideoURL: URL?
    private var currentVideoIsBundled = false
    private var generation = 0
    private var debounceWorkItem: DispatchWorkItem?
    private var pendingStart = false
    private var didRecreateDuringPendingStart = false
    private var startDeadline: Date?
    private var retryTimer: DispatchSourceTimer?
    private var lastWriterError: String?

    private let writerQueue = DispatchQueue(label: "dev.floatingimage.videowriter", qos: .userInitiated)

    var isActive: Bool { isPiPActive || (pipController?.isPictureInPictureActive ?? false) }

    override init() {
        super.init()
        activateAudioSession()
        player.isMuted = false
        player.volume = 0.01
        player.automaticallyWaitsToMinimizeStalling = false
        player.actionAtItemEnd = .none
        playerView.playerLayer.player = player
        // Do NOT create the PiP controller here: playerView is not in a
        // window yet, and a controller created against a detached
        // player layer can stay isPictureInPicturePossible == false
        // forever (v6 device diagnostic: video playing, frame shown,
        // but PiP never possible). ViewController calls
        // attachToWindow() from viewDidAppear instead.
        readyObservation = playerView.playerLayer.observe(\.isReadyForDisplay, options: [.new]) { [weak self] layer, _ in
            DispatchQueue.main.async {
                self?.onPreviewReady?(layer.isReadyForDisplay)
                if layer.isReadyForDisplay { self?.attemptStart() }
            }
        }
    }

    func update(image: UIImage) {
        currentImage = image
        generation += 1
        let token = generation
        onPreviewReady?(false)
        onStateChange?(isActive, "正在生成悬浮窗画面…")
        debounceWorkItem?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.generateVideo(image: image, token: token) }
        debounceWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4, execute: work)
    }

    /// Load the CI-generated known-good bundled video (default.mp4,
    /// H.264 yuv420p + silent AAC) so PiP can be tested on launch
    /// without depending on the runtime AVAssetWriter path.
    func loadBundledDefaultVideo() {
        guard let url = Bundle.main.url(forResource: "default", withExtension: "mp4") else {
            onStateChange?(false, "内置测试视频缺失，请选择图片")
            return
        }
        generation += 1
        onStateChange?(false, "正在加载内置画面…")
        installVideo(url: url, isBundled: true)
    }

    func start() {
        onStateChange?(false, "正在打开悬浮窗…")
        guard AVPictureInPictureController.isPictureInPictureSupported() else {
            onStateChange?(false, "这台手机不支持画中画悬浮窗"); return
        }
        // Layer is in the window by the time the user can tap. If a
        // controller exists but PiP is still impossible, it was likely
        // created against a detached layer — tear it down and recreate
        // fresh against the now-attached layer.
        if playerView.window != nil {
            if pipController == nil {
                setupControllerIfNeeded()
            } else if !isActive, pipController?.isPictureInPicturePossible == false {
                setupControllerIfNeeded(forceRecreate: true)
            }
        }
        guard pipController != nil else {
            onStateChange?(false, "悬浮窗初始化失败，请重开 App 再试"); return
        }
        guard currentImage != nil || currentVideoURL != nil else {
            onStateChange?(false, "请先选择图片"); return
        }
        if isActive { return }
        playNow()
        pendingStart = true
        didRecreateDuringPendingStart = false
        startDeadline = Date().addingTimeInterval(10)
        attemptStart()
        startRetryTimer()
    }

    func stop() {
        pendingStart = false
        stopRetryTimer()
        pipController?.stopPictureInPicture()
        presentedPlayerViewController?.dismiss(animated: true)
        presentedPlayerViewController = nil
        restorePreviewPlayer()
        playNow()
    }

    /// v10: system player route. Custom AVPictureInPictureController
    /// stayed isPictureInPicturePossible == false on device despite
    /// perfect diagnostics, so present AVPlayerViewController (which
    /// owns its PiP controller) with the same player. User taps the
    /// PiP button in the player controls or swipes home (auto PiP
    /// from inline, iOS 15).
    func makePlayerViewController() -> AVPlayerViewController {
        let controller = AVPlayerViewController()
        controller.player = player
        controller.delegate = self
        controller.allowsPictureInPicturePlayback = true
        controller.canStartPictureInPictureAutomaticallyFromInline = true
        controller.showsPlaybackControls = true
        controller.videoGravity = .resizeAspect
        presentedPlayerViewController = controller
        // Detach preview layer so the player drives only the system
        // player's layer while presented / in PiP.
        playerView.playerLayer.player = nil
        return controller
    }

    func resumePlayback() { playNow() }

    /// Called when main UI reappears; if system player was dismissed
    /// without PiP, reattach player to preview layer.
    func notePlayerDismissed() {
        guard !isPiPActive else { return }
        presentedPlayerViewController = nil
        restorePreviewPlayer()
        playNow()
    }

    private func restorePreviewPlayer() {
        if playerView.playerLayer.player == nil {
            playerView.playerLayer.player = player
        }
    }

    private func playNow() {
        activateAudioSession()
        player.isMuted = false
        player.volume = 0.01
        if player.currentItem?.status == .readyToPlay {
            player.playImmediately(atRate: 1.0)
        } else {
            player.play()
        }
    }

    /// Call once playerView is in the window hierarchy (e.g. from
    /// ViewController.viewDidAppear). Creating the controller before
    /// that can leave isPictureInPicturePossible permanently false.
    func attachToWindow() {
        setupControllerIfNeeded()
        playNow()
        attemptStart()
    }

    private func setupControllerIfNeeded(forceRecreate: Bool = false) {
        guard AVPictureInPictureController.isPictureInPictureSupported(),
              playerView.window != nil
        else { return }
        if pipController != nil, !forceRecreate { return }
        if isActive { return }
        // Tear down any stale controller and its KVO before recreating,
        // so observations never duplicate.
        possibleObservation?.invalidate()
        possibleObservation = nil
        pipController?.delegate = nil
        pipController = nil
        guard let controller = AVPictureInPictureController(playerLayer: playerView.playerLayer)
        else { return }
        controller.delegate = self
        controller.requiresLinearPlayback = false
        controller.canStartPictureInPictureAutomaticallyFromInline = true
        pipController = controller
        possibleObservation = controller.observe(\.isPictureInPicturePossible, options: [.new]) { [weak self] _, change in
            guard change.newValue == true else { return }
            DispatchQueue.main.async { self?.attemptStart() }
        }
    }

    private func activateAudioSession() {
        let session = AVAudioSession.sharedInstance()
        try? session.setCategory(.playback, mode: .default)
        try? session.setActive(true)
    }

    private func attemptStart() {
        guard pendingStart, let pipController else { return }
        if pipController.isPictureInPictureActive {
            pendingStart = false; stopRetryTimer(); return
        }
        if player.rate == 0 { playNow() }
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
            // One mid-retry recreation in case the controller created
            // on appear still never becomes possible.
            if !self.didRecreateDuringPendingStart,
               self.playerView.window != nil,
               self.pipController?.isPictureInPicturePossible == false,
               let deadline = self.startDeadline,
               Date() > deadline.addingTimeInterval(-8) {
                self.didRecreateDuringPendingStart = true
                self.setupControllerIfNeeded(forceRecreate: true)
            }
            self.attemptStart()
            if self.pendingStart {
                self.onStateChange?(false, "正在打开悬浮窗…\n" + self.diagnosticDetails())
            }
        }
        timer.resume()
        retryTimer = timer
    }

    private func stopRetryTimer() { retryTimer?.cancel(); retryTimer = nil }

    private func diagnosticDetails() -> String {
        let possible = pipController?.isPictureInPicturePossible ?? false
        let item = player.currentItem
        let itemState: String
        switch item?.status {
        case .readyToPlay: itemState = "视频正常"
        case .failed: itemState = "视频出错"
        case .unknown, .none: itemState = "视频未就绪"
        @unknown default: itemState = "视频未知"
        }
        let timeControl: String
        switch player.timeControlStatus {
        case .paused: timeControl = "paused"
        case .waitingToPlayAtSpecifiedRate: timeControl = "waiting"
        case .playing: timeControl = "playing"
        @unknown default: timeControl = "unknown"
        }
        let reason = player.reasonForWaitingToPlay?.rawValue ?? "无"
        func seconds(_ time: CMTime?) -> String {
            guard let time, time.isNumeric else { return "未知" }
            return String(format: "%.1f", CMTimeGetSeconds(time))
        }
        let layerFrame = playerView.playerLayer.frame
        let videoSize = item?.presentationSize ?? .zero
        var details = "v11 可打开=\(possible ? "是" : "否")，支持=\(AVPictureInPictureController.isPictureInPictureSupported() ? "是" : "否")，层=\(Int(layerFrame.width))x\(Int(layerFrame.height))，视频=\(Int(videoSize.width))x\(Int(videoSize.height))，窗口=\(playerView.window == nil ? "无" : "有")，隐藏=\(playerView.isHidden || playerView.playerLayer.isHidden ? "是" : "否")，透明度=\(playerView.alpha)/\(playerView.playerLayer.opacity)，\(itemState)，画面=\(playerView.playerLayer.isReadyForDisplay ? "已显示" : "未显示")，播放速率=\(player.rate)，状态=\(timeControl)，等待原因=\(reason)，时长=\(seconds(item?.duration))秒，当前=\(seconds(item?.currentTime()))秒，可持续播放=\(item?.isPlaybackLikelyToKeepUp == true ? "是" : "否")，缓冲空=\(item?.isPlaybackBufferEmpty == true ? "是" : "否")"
        if let error = player.error {
            details += "，播放器错误：\(error.localizedDescription)"
        }
        if let error = item?.error {
            details += "，视频错误：\(error.localizedDescription)"
        }
        if let lastWriterError {
            details += "，生成错误：\(lastWriterError)"
        }
        return details
    }

    private func diagnosticMessage() -> String {
        "悬浮窗没打开（" + diagnosticDetails() + "）。请重开 App 再试一次"
    }

    // MARK: - Video generation

    private func generateVideo(image: UIImage, token: Int) {
        writerQueue.async { [weak self] in
            let result = Self.writeLoopingVideo(image: image)
            DispatchQueue.main.async {
                guard let self else { return }
                guard token == self.generation else {
                    if case .success(let url) = result { try? FileManager.default.removeItem(at: url) }
                    return
                }
                switch result {
                case .failure(let error):
                    self.lastWriterError = error.localizedDescription
                    self.onStateChange?(false, "图片处理失败：\(error.localizedDescription)，请换一张图片再试")
                case .success(let url):
                    self.lastWriterError = nil
                    self.installVideo(url: url, isBundled: false)
                }
            }
        }
    }

    private func installVideo(url: URL, isBundled: Bool) {
        let oldURL = currentVideoIsBundled ? nil : currentVideoURL
        currentVideoURL = url
        currentVideoIsBundled = isBundled
        activateAudioSession()
        let item = AVPlayerItem(url: url)
        itemStatusObservation?.invalidate()
        itemStatusObservation = item.observe(\.status, options: [.new]) { [weak self] item, _ in
            DispatchQueue.main.async {
                guard let self else { return }
                if item.status == .readyToPlay {
                    self.onItemReady?()
                    self.playNow()
                    if !self.pendingStart && !self.isActive {
                        self.onStateChange?(false, "画面已就绪，点「开始悬浮窗」")
                    }
                    self.attemptStart()
                } else if item.status == .failed {
                    self.onStateChange?(false, "视频出错：\(item.error?.localizedDescription ?? "未知错误")，请换一张图片再试")
                }
            }
        }
        if let endObserver { NotificationCenter.default.removeObserver(endObserver) }
        endObserver = NotificationCenter.default.addObserver(
            forName: .AVPlayerItemDidPlayToEndTime, object: item, queue: .main
        ) { [weak self] _ in
            guard let self else { return }
            self.player.seek(to: .zero, toleranceBefore: .zero, toleranceAfter: .zero) { _ in
                self.playNow()
            }
        }
        item.preferredForwardBufferDuration = 1
        player.replaceCurrentItem(with: item)
        playNow()
        if let oldURL, oldURL != url {
            DispatchQueue.main.asyncAfter(deadline: .now() + 2) {
                try? FileManager.default.removeItem(at: oldURL)
            }
        }
        attemptStart()
    }

    private enum WriterError: LocalizedError {
        case message(String)
        var errorDescription: String? {
            switch self { case .message(let text): return text }
        }
    }

    /// 6-second, 10 fps, video-only H.264 MP4. Every frame gets a fresh
    /// buffer from the adaptor pool.
    private static func writeLoopingVideo(image: UIImage) -> Result<URL, Error> {
        guard let cgImage = image.cgImage else {
            return .failure(WriterError.message("图片无法读取"))
        }
        // Fixed 16:9 canvas: PiP stays impossible when the player
        // layer / video aspect ratio is wider than 16:9 (banner is
        // 1600x560 = 2.86:1), so letterbox the image into 1280x720.
        let width = 1280
        let height = 720

        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("floating-\(UUID().uuidString).mp4")
        let writer: AVAssetWriter
        do {
            writer = try AVAssetWriter(outputURL: url, fileType: .mp4)
        } catch { return .failure(error) }

        let videoInput = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264,
            AVVideoWidthKey: width,
            AVVideoHeightKey: height,
            AVVideoCompressionPropertiesKey: [
                AVVideoAverageBitRateKey: 1_500_000,
                AVVideoMaxKeyFrameIntervalKey: 1,
                AVVideoProfileLevelKey: AVVideoProfileLevelH264BaselineAutoLevel,
                AVVideoExpectedSourceFrameRateKey: 10
            ]
        ])
        videoInput.expectsMediaDataInRealTime = false
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(
            assetWriterInput: videoInput,
            sourcePixelBufferAttributes: [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
                kCVPixelBufferWidthKey as String: width,
                kCVPixelBufferHeightKey as String: height,
                kCVPixelBufferCGImageCompatibilityKey as String: true,
                kCVPixelBufferCGBitmapContextCompatibilityKey as String: true
            ]
        )
        guard writer.canAdd(videoInput) else {
            return .failure(WriterError.message("视频编码器不可用"))
        }
        writer.add(videoInput)
        guard writer.startWriting() else {
            return .failure(writer.error ?? WriterError.message("视频生成启动失败"))
        }
        writer.startSession(atSourceTime: .zero)

        let fps: Int32 = 10
        let frameCount = 60  // 6 seconds
        for frame in 0..<frameCount {
            var waited = 0
            while !videoInput.isReadyForMoreMediaData {
                if writer.status == .failed || writer.status == .cancelled {
                    return .failure(writer.error ?? WriterError.message("视频生成中断"))
                }
                Thread.sleep(forTimeInterval: 0.01)
                waited += 1
                if waited > 500 {  // 5 s: never hang forever
                    writer.cancelWriting()
                    return .failure(WriterError.message("视频生成超时"))
                }
            }
            guard let pool = adaptor.pixelBufferPool else {
                writer.cancelWriting()
                return .failure(WriterError.message("视频缓冲池不可用"))
            }
            var pixelBuffer: CVPixelBuffer?
            let status = CVPixelBufferPoolCreatePixelBuffer(nil, pool, &pixelBuffer)
            guard status == kCVReturnSuccess, let pixelBuffer,
                  draw(cgImage, into: pixelBuffer, width: width, height: height)
            else {
                writer.cancelWriting()
                return .failure(WriterError.message("图片绘制失败"))
            }
            let pts = CMTime(value: CMTimeValue(frame), timescale: fps)
            if !adaptor.append(pixelBuffer, withPresentationTime: pts) {
                let error = writer.error
                writer.cancelWriting()
                return .failure(error ?? WriterError.message("视频帧写入失败"))
            }
        }
        videoInput.markAsFinished()

        let semaphore = DispatchSemaphore(value: 0)
        writer.finishWriting { semaphore.signal() }
        if semaphore.wait(timeout: .now() + 15) == .timedOut {
            writer.cancelWriting()
            return .failure(WriterError.message("视频收尾超时"))
        }
        guard writer.status == .completed else {
            try? FileManager.default.removeItem(at: url)
            return .failure(writer.error ?? WriterError.message("视频生成失败"))
        }
        let size = (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int) ?? 0
        guard size > 0 else {
            try? FileManager.default.removeItem(at: url)
            return .failure(WriterError.message("生成的视频是空文件"))
        }
        return .success(url)
    }

    private static func draw(_ cgImage: CGImage, into pixelBuffer: CVPixelBuffer, width: Int, height: Int) -> Bool {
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
        ) else { return false }
        context.setFillColor(UIColor.black.cgColor)
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        context.translateBy(x: 0, y: CGFloat(height))
        context.scaleBy(x: 1, y: -1)
        let scale = min(CGFloat(width) / CGFloat(cgImage.width),
                        CGFloat(height) / CGFloat(cgImage.height))
        let drawWidth = CGFloat(cgImage.width) * scale
        let drawHeight = CGFloat(cgImage.height) * scale
        context.draw(cgImage, in: CGRect(
            x: (CGFloat(width) - drawWidth) / 2,
            y: (CGFloat(height) - drawHeight) / 2,
            width: drawWidth, height: drawHeight))
        return true
    }
}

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
        onStateChange?(false, "悬浮窗打开失败：\(error.localizedDescription)，再点一次开始试试")
    }

    func pictureInPictureControllerDidStopPictureInPicture(
        _ pictureInPictureController: AVPictureInPictureController
    ) {
        pendingStart = false
        stopRetryTimer()
        onStateChange?(false, "悬浮窗已关闭")
        playNow()
    }

    func pictureInPictureController(
        _ pictureInPictureController: AVPictureInPictureController,
        restoreUserInterfaceForPictureInPictureStopWithCompletionHandler
            completionHandler: @escaping (Bool) -> Void
    ) {
        completionHandler(true)
    }
}

// MARK: - AVPlayerViewControllerDelegate (v10 system player PiP)

extension PiPManager: AVPlayerViewControllerDelegate {
    func playerViewControllerWillStartPictureInPicture(
        _ playerViewController: AVPlayerViewController
    ) {
        isPiPActive = true
        onStateChange?(true, "悬浮窗已打开，去快手开直播吧")
    }

    func playerViewControllerDidStartPictureInPicture(
        _ playerViewController: AVPlayerViewController
    ) {
        isPiPActive = true
        onStateChange?(true, "悬浮窗已打开，去快手开直播吧")
    }

    func playerViewController(
        _ playerViewController: AVPlayerViewController,
        failedToStartPictureInPictureWithError error: Error
    ) {
        isPiPActive = false
        onStateChange?(false, "悬浮窗打开失败：\(error.localizedDescription)，再点一次开始试试")
    }

    func playerViewControllerWillStopPictureInPicture(
        _ playerViewController: AVPlayerViewController
    ) {
        // Keep isPiPActive until didStop so UI state stays consistent.
    }

    func playerViewControllerDidStopPictureInPicture(
        _ playerViewController: AVPlayerViewController
    ) {
        isPiPActive = false
        presentedPlayerViewController = nil
        restorePreviewPlayer()
        onStateChange?(false, "悬浮窗已关闭")
        playNow()
    }

    func playerViewController(
        _ playerViewController: AVPlayerViewController,
        restoreUserInterfaceForPictureInPictureStopWithCompletionHandler
            completionHandler: @escaping (Bool) -> Void
    ) {
        completionHandler(true)
    }
}
