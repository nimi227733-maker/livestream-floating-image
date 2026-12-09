import PhotosUI
import UIKit

final class ViewController: UIViewController {
    private let pipManager = PiPManager()
    private var pickedImage: UIImage?

    private let statusLabel = UILabel()
    private let opacityLabel = UILabel()
    private let opacitySlider = UISlider()
    private let startStopButton = UIButton(type: .system)
    private var previewAspectConstraint: NSLayoutConstraint?
    // Preview is the AVPlayerLayer itself (the image rendered as a
    // looping video), which is also the PiP source.
    private let previewContainer = UIView()
    /// Still-image preview shown until the video layer displays frames,
    /// then faded out so the AVPlayerLayer is fully visible for PiP.
    private let previewImageView = UIImageView()

    // Segmented-control choices, kept in sync with the titles below.
    private let aspectChoices: [CGFloat?] = [nil, 16.0 / 9.0, 4.0 / 3.0, 1.0, 9.0 / 16.0]
    private let backgroundChoices: [UIColor] = [.black, .white, .gray]

    private let aspectControl = UISegmentedControl(
        items: ["原图", "16:9", "4:3", "1:1", "9:16"]
    )
    private let fillControl = UISegmentedControl(items: ["完整显示", "填满裁剪"])
    private let backgroundControl = UISegmentedControl(items: ["黑底", "白底", "灰底"])

    override func viewDidLoad() {
        super.viewDidLoad()
        title = "直播悬浮图 v10"
        view.backgroundColor = .systemBackground
        buildUI()
        pipManager.onStateChange = { [weak self] isActive, message in
            self?.statusLabel.text = message
            self?.startStopButton.setTitle(
                isActive ? "关闭悬浮窗" : "开始悬浮窗", for: .normal
            )
        }
        pipManager.onItemReady = { [weak self] in
            guard let self else { return }
            self.previewImageView.alpha = 0; self.previewImageView.isHidden = true
        }
        pipManager.onPreviewReady = { [weak self] ready in
            guard let self else { return }
            if ready {
                self.previewImageView.alpha = 0
                self.previewImageView.isHidden = true
            }
        }
        // Default: bundled known-good video, playable/testable on
        // launch without runtime video generation. Picking an image
        // switches to the custom-image path.
        pickedImage = UIImage(named: "banner") ?? ImageRenderer.placeholder()
        if let pickedImage {
            previewImageView.image = pickedImage
        }
        statusLabel.text = "正在加载内置画面…"
        pipManager.loadBundledDefaultVideo()
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        // playerView is in the window now — safe to create the PiP
        // controller against its layer.
        pipManager.attachToWindow()
        pipManager.notePlayerDismissed()
    }

    // MARK: - UI construction

    private func buildUI() {
        // Title + preview pinned outside the scroll view so the
        // AVPlayerLayer is always fully visible and never clipped
        // by scrolling (PiP requires a visible layer).
        let titleLabel = UILabel()
        titleLabel.text = "直播悬浮图 v10"
        titleLabel.font = .systemFont(ofSize: 28, weight: .bold)
        titleLabel.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(titleLabel)
        previewContainer.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(previewContainer)
        NSLayoutConstraint.activate([
            titleLabel.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor, constant: 12),
            titleLabel.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 20),
            previewContainer.topAnchor.constraint(equalTo: titleLabel.bottomAnchor, constant: 12),
            previewContainer.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 20),
            previewContainer.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -20)
        ])
        // v9: 16:9 height set unconditionally here (not in viewDidLoad
        // after the fact) at required priority. Player layer wider
        // than 16:9 keeps PiP impossible; banner itself is 2.86:1.
        let aspect = previewContainer.heightAnchor.constraint(
            equalTo: previewContainer.widthAnchor, multiplier: 9.0 / 16.0
        )
        aspect.priority = .required
        aspect.isActive = true
        previewAspectConstraint = aspect
        previewContainer.setContentHuggingPriority(.defaultLow, for: .vertical)
        previewContainer.setContentCompressionResistancePriority(.defaultLow, for: .vertical)

        let scrollView = UIScrollView()
        scrollView.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(scrollView)

        let stack = UIStackView()
        stack.axis = .vertical
        stack.spacing = 16
        stack.translatesAutoresizingMaskIntoConstraints = false
        scrollView.addSubview(stack)

        NSLayoutConstraint.activate([
            scrollView.topAnchor.constraint(equalTo: previewContainer.bottomAnchor, constant: 16),
            scrollView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            scrollView.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            scrollView.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            stack.topAnchor.constraint(equalTo: scrollView.contentLayoutGuide.topAnchor, constant: 16),
            stack.leadingAnchor.constraint(equalTo: scrollView.frameLayoutGuide.leadingAnchor, constant: 20),
            stack.trailingAnchor.constraint(equalTo: scrollView.frameLayoutGuide.trailingAnchor, constant: -20),
            stack.bottomAnchor.constraint(equalTo: scrollView.contentLayoutGuide.bottomAnchor, constant: -24)
        ])

        // AVPlayerLayer preview / PiP source.
        let preview = previewContainer
        preview.backgroundColor = .black
        let pipView = pipManager.playerView
        pipView.translatesAutoresizingMaskIntoConstraints = false
        pipView.setContentHuggingPriority(.defaultLow, for: .horizontal)
        pipView.setContentHuggingPriority(.defaultLow, for: .vertical)
        pipView.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        pipView.setContentCompressionResistancePriority(.defaultLow, for: .vertical)
        preview.addSubview(pipView)
        NSLayoutConstraint.activate([
            pipView.topAnchor.constraint(equalTo: preview.topAnchor),
            pipView.leadingAnchor.constraint(equalTo: preview.leadingAnchor),
            pipView.trailingAnchor.constraint(equalTo: preview.trailingAnchor),
            pipView.bottomAnchor.constraint(equalTo: preview.bottomAnchor)
        ])
        previewImageView.contentMode = .scaleAspectFit
        previewImageView.backgroundColor = .black
        previewImageView.translatesAutoresizingMaskIntoConstraints = false
        // Banner intrinsic size (1600x560) must not drive container height.
        previewImageView.setContentHuggingPriority(.defaultLow, for: .horizontal)
        previewImageView.setContentHuggingPriority(.defaultLow, for: .vertical)
        previewImageView.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        previewImageView.setContentCompressionResistancePriority(.defaultLow, for: .vertical)
        preview.addSubview(previewImageView)
        NSLayoutConstraint.activate([
            previewImageView.topAnchor.constraint(equalTo: preview.topAnchor),
            previewImageView.leadingAnchor.constraint(equalTo: preview.leadingAnchor),
            previewImageView.trailingAnchor.constraint(equalTo: preview.trailingAnchor),
            previewImageView.bottomAnchor.constraint(equalTo: preview.bottomAnchor)
        ])

        let pickButton = makeButton(title: "选择图片", filled: false)
        pickButton.addTarget(self, action: #selector(pickImage), for: .touchUpInside)

        startStopButton.setTitle("开始悬浮窗", for: .normal)
        styleButton(startStopButton, filled: true)
        startStopButton.addTarget(self, action: #selector(togglePiP), for: .touchUpInside)

        statusLabel.text = "正在加载内置画面…"
        statusLabel.font = .systemFont(ofSize: 15)
        statusLabel.textColor = .secondaryLabel
        statusLabel.numberOfLines = 0

        aspectControl.selectedSegmentIndex = 0
        fillControl.selectedSegmentIndex = 0
        backgroundControl.selectedSegmentIndex = 0
        for control in [aspectControl, fillControl, backgroundControl] {
            control.addTarget(self, action: #selector(settingsChanged), for: .valueChanged)
        }

        opacitySlider.minimumValue = 0.2
        opacitySlider.maximumValue = 1.0
        opacitySlider.value = 1.0
        opacitySlider.addTarget(self, action: #selector(settingsChanged), for: .valueChanged)
        opacityLabel.font = .systemFont(ofSize: 15)

        let helpLabel = UILabel()
        helpLabel.text = """
        用法：选好图片 → 点「开始悬浮窗」→ 在播放器里点画中画按钮（或上滑回桌面）→ 切到快手开直播，图片会悬浮在上面，可以用手指拖到任意位置，双指捏合可以放大缩小。
        注意：悬浮窗本身不能变透明，上面调的是图片的不透明度；点一下悬浮窗可能会出现系统按钮，这是苹果画中画自带的。
        """
        helpLabel.font = .systemFont(ofSize: 14)
        helpLabel.textColor = .secondaryLabel
        helpLabel.numberOfLines = 0

        stack.addArrangedSubview(pickButton)
        stack.addArrangedSubview(makeSectionLabel("窗口比例"))
        stack.addArrangedSubview(aspectControl)
        stack.addArrangedSubview(makeSectionLabel("图片显示方式"))
        stack.addArrangedSubview(fillControl)
        stack.addArrangedSubview(makeSectionLabel("背景颜色"))
        stack.addArrangedSubview(backgroundControl)
        stack.addArrangedSubview(opacityLabel)
        stack.addArrangedSubview(opacitySlider)
        stack.addArrangedSubview(startStopButton)
        stack.addArrangedSubview(statusLabel)
        stack.addArrangedSubview(helpLabel)
    }

    private func makeSectionLabel(_ text: String) -> UILabel {
        let label = UILabel()
        label.text = text
        label.font = .systemFont(ofSize: 15, weight: .semibold)
        return label
    }

    private func makeButton(title: String, filled: Bool) -> UIButton {
        let button = UIButton(type: .system)
        button.setTitle(title, for: .normal)
        styleButton(button, filled: filled)
        return button
    }

    private func styleButton(_ button: UIButton, filled: Bool) {
        button.titleLabel?.font = .systemFont(ofSize: 18, weight: .semibold)
        button.layer.cornerRadius = 12
        button.contentEdgeInsets = UIEdgeInsets(top: 14, left: 16, bottom: 14, right: 16)
        if filled {
            button.backgroundColor = .systemBlue
            button.setTitleColor(.white, for: .normal)
        } else {
            button.backgroundColor = .secondarySystemBackground
        }
    }

    // MARK: - Actions

    @objc private func pickImage() {
        var configuration = PHPickerConfiguration()
        configuration.filter = .images
        configuration.selectionLimit = 1
        let picker = PHPickerViewController(configuration: configuration)
        picker.delegate = self
        present(picker, animated: true)
    }

    @objc private func togglePiP() {
        if pipManager.isActive {
            pipManager.stop()
        } else {
            // v10: present the system player; user taps its PiP
            // button (top corner) or swipes home for auto PiP.
            statusLabel.text = "点播放器上的画中画按钮，或上滑回桌面，悬浮窗就会打开"
            let playerVC = pipManager.makePlayerViewController()
            present(playerVC, animated: true) { [weak self] in
                self?.pipManager.resumePlayback()
            }
        }
    }

    @objc private func settingsChanged() {
        refreshRenderedImage()
    }

    private func refreshRenderedImage() {
        guard let pickedImage else { return }
        let aspect = aspectChoices[aspectControl.selectedSegmentIndex]
        let rendered = ImageRenderer.render(
            image: pickedImage,
            aspectRatio: aspect,
            fillMode: fillControl.selectedSegmentIndex == 0 ? .fit : .fill,
            opacity: CGFloat(opacitySlider.value),
            background: backgroundChoices[backgroundControl.selectedSegmentIndex]
        )
        opacityLabel.text = "图片不透明度：\(Int(opacitySlider.value * 100))%"

        // Preview box stays 16:9 regardless of image aspect (PiP
        // requirement); video letterboxes inside it.

        previewImageView.image = rendered
        previewImageView.isHidden = false
        previewImageView.alpha = 1
        pipManager.update(image: rendered)
    }
}

// MARK: - PHPickerViewControllerDelegate

extension ViewController: PHPickerViewControllerDelegate {
    func picker(
        _ picker: PHPickerViewController,
        didFinishPicking results: [PHPickerResult]
    ) {
        picker.dismiss(animated: true)
        guard let provider = results.first?.itemProvider,
              provider.canLoadObject(ofClass: UIImage.self) else { return }
        provider.loadObject(ofClass: UIImage.self) { [weak self] object, _ in
            guard let image = object as? UIImage else { return }
            DispatchQueue.main.async {
                self?.pickedImage = image
                self?.statusLabel.text = "图片已选好，点「开始悬浮窗」"
                self?.refreshRenderedImage()
            }
        }
    }
}
