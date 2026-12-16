import PhotosUI
import UIKit

final class ViewController: UIViewController {
    private let pipManager = PiPManager()
    private let statusLabel = UILabel()
    private let startStopButton = UIButton(type: .system)
    private let previewContainer = UIView()
    private let diagLabel = UILabel()

    override func viewDidLoad() {
        super.viewDidLoad()
        title = "直播悬浮图 v14"
        view.backgroundColor = .systemBackground
        buildUI()
        pipManager.onStateChange = { [weak self] isActive, message in
            self?.statusLabel.text = message
            self?.startStopButton.setTitle(
                isActive ? "关闭悬浮窗" : "开始悬浮窗", for: .normal
            )
        }
        pipManager.onDiagnostics = { [weak self] text in self?.diagLabel.text = text }
        diagLabel.font = .systemFont(ofSize: 12)
        diagLabel.textColor = .tertiaryLabel
        diagLabel.numberOfLines = 0
        statusLabel.text = "画面已就绪，上面是全皮肤免root 石头.bond，下面是北京时间，每秒更新。点「开始悬浮窗」"
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        pipManager.attachToWindow()
    }

    private func buildUI() {
        let titleLabel = UILabel()
        titleLabel.text = "直播悬浮图 v14"
        titleLabel.font = .systemFont(ofSize: 28, weight: .bold)
        titleLabel.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(titleLabel)

        previewContainer.backgroundColor = .white
        previewContainer.layer.borderColor = UIColor.separator.cgColor
        previewContainer.layer.borderWidth = 1
        previewContainer.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(previewContainer)
        NSLayoutConstraint.activate([
            titleLabel.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor, constant: 12),
            titleLabel.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 20),
            previewContainer.topAnchor.constraint(equalTo: titleLabel.bottomAnchor, constant: 12),
            previewContainer.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 20),
            previewContainer.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -20),
            previewContainer.heightAnchor.constraint(
                equalTo: previewContainer.widthAnchor, multiplier: 9.0 / 16.0)
        ])

        let pipView = pipManager.previewView
        pipView.translatesAutoresizingMaskIntoConstraints = false
        previewContainer.addSubview(pipView)
        NSLayoutConstraint.activate([
            pipView.topAnchor.constraint(equalTo: previewContainer.topAnchor),
            pipView.leadingAnchor.constraint(equalTo: previewContainer.leadingAnchor),
            pipView.trailingAnchor.constraint(equalTo: previewContainer.trailingAnchor),
            pipView.bottomAnchor.constraint(equalTo: previewContainer.bottomAnchor)
        ])

        let pickButton = UIButton(type: .system)
        pickButton.setTitle("换一张图片（时间照样显示）", for: .normal)
        styleButton(pickButton, filled: false)
        pickButton.addTarget(self, action: #selector(pickImage), for: .touchUpInside)

        startStopButton.setTitle("开始悬浮窗", for: .normal)
        styleButton(startStopButton, filled: true)
        startStopButton.addTarget(self, action: #selector(togglePiP), for: .touchUpInside)

        statusLabel.font = .systemFont(ofSize: 15)
        statusLabel.textColor = .secondaryLabel
        statusLabel.numberOfLines = 0

        let helpLabel = UILabel()
        helpLabel.text = """
        用法：点「开始悬浮窗」→ 切到快手开直播，悬浮窗会显示全皮肤免root 石头.bond 和北京时间，秒数每秒跳。可以拖动位置，双指捏合放大缩小。
        """
        helpLabel.font = .systemFont(ofSize: 14)
        helpLabel.textColor = .secondaryLabel
        helpLabel.numberOfLines = 0

        let stack = UIStackView(arrangedSubviews: [
            pickButton, startStopButton, statusLabel, helpLabel, diagLabel
        ])
        stack.axis = .vertical
        stack.spacing = 16
        stack.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: previewContainer.bottomAnchor, constant: 20),
            stack.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 20),
            stack.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -20)
        ])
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
            pipManager.start()
        }
    }
}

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
                self?.pipManager.setImage(image)
                self?.statusLabel.text = "图片已换好，点「开始悬浮窗」"
            }
        }
    }
}
