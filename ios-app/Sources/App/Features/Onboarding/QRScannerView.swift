import AVFoundation
import SwiftUI

/// Minimalist QR scanner used only during the 30-second one-time pairing flow.
struct QRScannerSheet: View {
    let onScanned: (String) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var permissionDenied = false

    var body: some View {
        NavigationStack {
            ZStack {
                VibeColor.obsidianSurface.ignoresSafeArea()
                if permissionDenied {
                    VStack(spacing: 16) {
                        Image(systemName: "camera.viewfinder")
                            .font(.system(size: 36, weight: .light))
                            .foregroundStyle(VibeColor.obsidianMuted)
                        Text("尚未开启相机权限")
                            .font(VibeType.sheetTitle)
                            .foregroundStyle(VibeColor.obsidianInk)
                        Text("请在系统设置中允许 VibeBean 使用相机，以便扫描电脑端的一次性配对二维码。")
                            .font(VibeType.body)
                            .foregroundStyle(VibeColor.obsidianMuted)
                            .multilineTextAlignment(.center)
                            .padding(.horizontal, 28)
                        Button {
                            if let url = URL(string: UIApplication.openSettingsURLString) {
                                UIApplication.shared.open(url)
                            }
                        } label: {
                            Text("前往系统设置")
                                .font(VibeType.itemTitle)
                                .foregroundStyle(VibeColor.obsidianSurface)
                                .frame(maxWidth: .infinity)
                                .frame(height: VibeSpace.buttonHeight)
                                .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(VibeColor.obsidianInk))
                        }
                        .padding(.horizontal, 28)
                        .padding(.top, 6)
                    }
                } else {
                    QRCameraPreview(
                        onCode: { code in
                            VibeFeedback.success()
                            onScanned(code)
                            dismiss()
                        },
                        onPermissionDenied: { permissionDenied = true }
                    )
                    .ignoresSafeArea()

                    VStack {
                        Spacer()
                        RoundedRectangle(cornerRadius: 24, style: .continuous)
                            .strokeBorder(Color.white.opacity(0.85), lineWidth: 2)
                            .frame(width: 236, height: 236)
                            .background(Color.clear)
                        Spacer()
                        Text("对准电脑 Frank 工作台的一次性配对二维码")
                            .font(VibeType.caption)
                            .foregroundStyle(VibeColor.obsidianInk)
                            .padding(.horizontal, 16)
                            .padding(.vertical, 10)
                            .background(.ultraThinMaterial, in: Capsule())
                            .padding(.bottom, 36)
                    }
                }
            }
            .navigationTitle("扫码连接")
            .navigationBarTitleDisplayMode(.inline)
            .toolbarColorScheme(.dark, for: .navigationBar)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") { dismiss() }
                        .foregroundStyle(VibeColor.obsidianInk)
                }
            }
        }
    }
}

private struct QRCameraPreview: UIViewControllerRepresentable {
    let onCode: (String) -> Void
    let onPermissionDenied: () -> Void

    func makeUIViewController(context: Context) -> ScannerController {
        let controller = ScannerController()
        controller.onCode = onCode
        controller.onPermissionDenied = onPermissionDenied
        return controller
    }

    func updateUIViewController(_ uiViewController: ScannerController, context: Context) {}
}

private final class ScannerController: UIViewController, AVCaptureMetadataOutputObjectsDelegate {
    var onCode: ((String) -> Void)?
    var onPermissionDenied: (() -> Void)?
    private let session = AVCaptureSession()
    private let sessionQueue = DispatchQueue(label: "dev.noah.vibebean.qr.session")
    private var previewLayer: AVCaptureVideoPreviewLayer?
    private var delivered = false
    private var isActive = true

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .black
        checkAndConfigure()
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        previewLayer?.frame = view.bounds
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        isActive = false
        let capture = session
        sessionQueue.async {
            if capture.isRunning { capture.stopRunning() }
        }
    }

    private func checkAndConfigure() {
        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .authorized:
            configureSession()
        case .notDetermined:
            AVCaptureDevice.requestAccess(for: .video) { [weak self] granted in
                DispatchQueue.main.async {
                    guard let self, self.isActive else { return }
                    if granted { self.configureSession() }
                    else { self.onPermissionDenied?() }
                }
            }
        default:
            onPermissionDenied?()
        }
    }

    private func configureSession() {
        guard isActive else { return }
        guard let device = AVCaptureDevice.default(for: .video),
              let input = try? AVCaptureDeviceInput(device: device),
              session.canAddInput(input) else {
            onPermissionDenied?()
            return
        }
        session.addInput(input)
        let output = AVCaptureMetadataOutput()
        guard session.canAddOutput(output) else {
            onPermissionDenied?()
            return
        }
        session.addOutput(output)
        guard output.availableMetadataObjectTypes.contains(.qr) else {
            onPermissionDenied?()
            return
        }
        output.setMetadataObjectsDelegate(self, queue: .main)
        output.metadataObjectTypes = [.qr]

        let layer = AVCaptureVideoPreviewLayer(session: session)
        layer.videoGravity = .resizeAspectFill
        layer.frame = view.bounds
        view.layer.addSublayer(layer)
        previewLayer = layer

        let capture = session
        sessionQueue.async { [weak self] in
            guard self != nil else { return }
            if !capture.isRunning { capture.startRunning() }
        }
    }

    func metadataOutput(
        _ output: AVCaptureMetadataOutput,
        didOutput metadataObjects: [AVMetadataObject],
        from connection: AVCaptureConnection
    ) {
        guard !delivered,
              let object = metadataObjects.first as? AVMetadataMachineReadableCodeObject,
              let value = object.stringValue, !value.isEmpty else { return }
        delivered = true
        let capture = session
        sessionQueue.async {
            if capture.isRunning { capture.stopRunning() }
        }
        onCode?(value)
    }
}
