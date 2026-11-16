import AVFoundation
import SwiftUI
import UIKit

/// Live camera code scanner (QR only, straight from the camera —
/// never from photos). Shows a plain message when the camera
/// cannot be used.
struct QRCodeScannerView: UIViewControllerRepresentable {
    var onCode: (String) -> Void
    var onUnavailable: (String) -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(onCode: onCode, onUnavailable: onUnavailable)
    }

    func makeUIViewController(context: Context) -> ScannerViewController {
        let controller = ScannerViewController()
        controller.coordinator = context.coordinator
        return controller
    }

    func updateUIViewController(_ controller: ScannerViewController, context: Context) {}

    static func dismantleUIViewController(
        _ controller: ScannerViewController, coordinator: Coordinator
    ) {
        controller.stopScanning()
    }

    final class Coordinator: NSObject, AVCaptureMetadataOutputObjectsDelegate {
        private let onCode: (String) -> Void
        private let onUnavailable: (String) -> Void
        private var delivered = false

        init(onCode: @escaping (String) -> Void,
             onUnavailable: @escaping (String) -> Void) {
            self.onCode = onCode
            self.onUnavailable = onUnavailable
        }

        func reportUnavailable(_ message: String) {
            DispatchQueue.main.async { [weak self] in self?.onUnavailable(message) }
        }

        func metadataOutput(
            _ output: AVCaptureMetadataOutput,
            didOutput metadataObjects: [AVMetadataObject],
            from connection: AVCaptureConnection
        ) {
            guard !delivered,
                  let object = metadataObjects
                    .compactMap({ $0 as? AVMetadataMachineReadableCodeObject })
                    .first,
                  let value = object.stringValue, !value.isEmpty else { return }
            delivered = true
            onCode(value)
        }
    }
}

final class ScannerViewController: UIViewController {
    weak var coordinator: QRCodeScannerView.Coordinator?
    private let session = AVCaptureSession()
    private let sessionQueue = DispatchQueue(label: "win.tinyweb.scanner")
    private var previewLayer: AVCaptureVideoPreviewLayer?
    private var started = false

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .black
        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .authorized:
            startScanning()
        case .notDetermined:
            AVCaptureDevice.requestAccess(for: .video) { [weak self] granted in
                guard let self else { return }
                if granted {
                    self.startScanning()
                } else {
                    self.coordinator?.reportUnavailable(
                        "TinyWeb needs the camera to scan codes. Allow camera use in Settings, then try again.")
                }
            }
        default:
            coordinator?.reportUnavailable(
                "TinyWeb needs the camera to scan codes. Allow camera use in Settings, then try again.")
        }
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        previewLayer?.frame = view.layer.bounds
    }

    func startScanning() {
        sessionQueue.async { [weak self] in
            guard let self, !self.started else { return }
            guard let device = AVCaptureDevice.default(for: .video),
                  let input = try? AVCaptureDeviceInput(device: device),
                  self.session.canAddInput(input) else {
                self.coordinator?.reportUnavailable(
                    "This phone cannot scan codes right now. Try again on a phone with a camera.")
                return
            }
            self.session.addInput(input)
            let output = AVCaptureMetadataOutput()
            guard self.session.canAddOutput(output) else {
                self.coordinator?.reportUnavailable(
                    "This phone cannot scan codes right now. Try again on a phone with a camera.")
                return
            }
            self.session.addOutput(output)
            output.setMetadataObjectsDelegate(self.coordinator, queue: .main)
            output.metadataObjectTypes = [.qr]
            self.started = true
            DispatchQueue.main.async {
                let layer = AVCaptureVideoPreviewLayer(session: self.session)
                layer.videoGravity = .resizeAspectFill
                layer.frame = self.view.layer.bounds
                self.view.layer.addSublayer(layer)
                self.previewLayer = layer
            }
            self.session.startRunning()
        }
    }

    func stopScanning() {
        sessionQueue.async { [weak self] in
            guard let self, self.started else { return }
            self.session.stopRunning()
            self.started = false
        }
    }
}

/// Sheet wrapper: a title, the live scanner, and a way back.
struct CodeScannerSheet: View {
    let title: String
    var onCode: (String) -> Void
    var onUnavailable: (String) -> Void
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            ZStack {
                QRCodeScannerView(
                    onCode: { value in
                        dismiss()
                        onCode(value)
                    },
                    onUnavailable: { message in
                        dismiss()
                        onUnavailable(message)
                    }
                )
                .ignoresSafeArea()
                Text("Point the camera at the code")
                    .font(.subheadline)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 8)
                    .glassEffect(.regular, in: Capsule())
                    .frame(maxHeight: .infinity, alignment: .bottom)
                    .padding(.bottom, 32)
            }
            .navigationTitle(title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
            }
        }
    }
}
