import UIKit
import AVFoundation

/// 掃 daemon.py --pair（配對）或 host.py（單一遊戲）顯示的 QR code。掃到文字就交給 onResult（由呼叫端決定是不是有效連線）。
final class ScannerViewController: UIViewController, AVCaptureMetadataOutputObjectsDelegate {
    var onResult: ((String) -> Void)?
    var onCancel: (() -> Void)?
    /// 哪些 QR 內容算數（預設：host.py 的單一遊戲連結）。不算的就繼續掃。
    var accepts: (String) -> Bool = { Link.parse($0) != nil }
    private let session = AVCaptureSession()
    private var preview: AVCaptureVideoPreviewLayer?
    private let hint = UILabel()
    private var done = false

    override var supportedInterfaceOrientations: UIInterfaceOrientationMask { .landscape }
    override var prefersStatusBarHidden: Bool { true }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .black
        hint.text = NSLocalizedString("Point the camera at the QR code shown on the Mac", comment: "")
        hint.textColor = .white
        hint.font = .preferredFont(forTextStyle: .callout)
        hint.numberOfLines = 0
        hint.textAlignment = .center
        hint.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(hint)
        let close = UIButton(type: .system)
        close.setTitle(NSLocalizedString("Cancel", comment: ""), for: .normal)
        close.tintColor = .white
        close.addAction(UIAction { [weak self] _ in self?.onCancel?() }, for: .touchUpInside)
        close.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(close)
        NSLayoutConstraint.activate([
            hint.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            hint.bottomAnchor.constraint(equalTo: view.safeAreaLayoutGuide.bottomAnchor, constant: -12),
            hint.widthAnchor.constraint(lessThanOrEqualTo: view.widthAnchor, multiplier: 0.8),
            close.leadingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.leadingAnchor, constant: 16),
            close.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor, constant: 8),
            close.heightAnchor.constraint(equalToConstant: 44),
        ])
        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .authorized: configure()
        case .notDetermined:
            AVCaptureDevice.requestAccess(for: .video) { ok in
                DispatchQueue.main.async { ok ? self.configure() : self.showDenied() }
            }
        default: showDenied()
        }
    }

    private func showDenied() {
        hint.text = NSLocalizedString("Camera access is off. Enable it in Settings, or paste the link instead.", comment: "")
    }

    private func configure() {
        guard let device = AVCaptureDevice.default(for: .video), let input = try? AVCaptureDeviceInput(device: device),
              session.canAddInput(input) else {
            hint.text = NSLocalizedString("No camera available. Paste the link instead.", comment: "")
            return
        }
        session.addInput(input)
        let output = AVCaptureMetadataOutput()
        guard session.canAddOutput(output) else { return }
        session.addOutput(output)
        output.setMetadataObjectsDelegate(self, queue: .main)
        output.metadataObjectTypes = [.qr]
        let layer = AVCaptureVideoPreviewLayer(session: session)
        layer.videoGravity = .resizeAspectFill
        layer.frame = view.bounds
        view.layer.insertSublayer(layer, at: 0)
        preview = layer
        updateOrientation()
        DispatchQueue.global(qos: .userInitiated).async { self.session.startRunning() }
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        preview?.frame = view.bounds
        updateOrientation()
    }

    private func updateOrientation() {
        guard let conn = preview?.connection, let scene = view.window?.windowScene else { return }
        let angle: CGFloat = scene.interfaceOrientation == .landscapeLeft ? 180 : 0
        if conn.isVideoRotationAngleSupported(angle) { conn.videoRotationAngle = angle }
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        if session.isRunning { DispatchQueue.global().async { self.session.stopRunning() } }
    }

    func metadataOutput(_ output: AVCaptureMetadataOutput, didOutput objects: [AVMetadataObject], from connection: AVCaptureConnection) {
        guard !done, let text = (objects.first as? AVMetadataMachineReadableCodeObject)?.stringValue,
              accepts(text) else { return }   // 不是連線的 QR 就繼續掃
        done = true
        UINotificationFeedbackGenerator().notificationOccurred(.success)
        onResult?(text)
    }
}
