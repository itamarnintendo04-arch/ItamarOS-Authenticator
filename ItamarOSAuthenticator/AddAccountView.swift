import SwiftUI
import AVFoundation
import PhotosUI
import CoreImage
import UIKit

@MainActor
struct AddAccountView: View {
    @EnvironmentObject private var vault: OTPVault
    @Environment(\.dismiss) private var dismiss
    @State private var scan = false
    @State private var photo: PhotosPickerItem?
    @State private var issuer = ""
    @State private var label = ""
    @State private var secret = ""
    @State private var counterBased = false
    @State private var digits = 6

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Button { scan = true } label: { Label("Scan a QR code", systemImage: "qrcode.viewfinder") }
                    PhotosPicker(selection: $photo, matching: .images) {
                        Label("Import QR code from Photos", systemImage: "photo.on.rectangle")
                    }
                } footer: {
                    Text("Works with setup QR codes and with Google Authenticator “Transfer accounts” export codes.")
                }
                Section("Or enter a setup key") {
                    TextField("Service (e.g. Google)", text: $issuer)
                    TextField("Account email or username", text: $label)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    SecureField("Your key", text: $secret)
                        .textInputAutocapitalization(.characters)
                        .autocorrectionDisabled()
                    Picker("Type of key", selection: $counterBased) {
                        Text("Time based").tag(false)
                        Text("Counter based").tag(true)
                    }
                    Picker("Digits", selection: $digits) {
                        Text("6").tag(6)
                        Text("8").tag(8)
                    }
                    Button("Add account") {
                        do {
                            try vault.addManual(issuer: issuer, label: label, secret: secret,
                                                counterBased: counterBased, digits: digits)
                            dismiss()
                        } catch { vault.message = error.localizedDescription }
                    }
                    .disabled(label.trimmingCharacters(in: .whitespaces).isEmpty || secret.isEmpty)
                }
                Section {
                    Text("Setup keys must come from the service you're connecting. Never share your setup key or verification codes.")
                        .font(.footnote)
                }
            }
            .navigationTitle("Add Account")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .navigationBarTrailing) { Button("Done") { dismiss() } } }
            .sheet(isPresented: $scan) {
                QRScannerSheet { value in
                    scan = false
                    if vault.importLink(value) { dismiss() }
                }
            }
            .onChange(of: photo) { item in
                guard let item else { return }
                Task {
                    defer { photo = nil }
                    guard let data = try? await item.loadTransferable(type: Data.self),
                          let value = QRImageReader.firstCode(in: data) else {
                        vault.message = "No QR code was found in that image."
                        return
                    }
                    if vault.importLink(value) { dismiss() }
                }
            }
        }
    }
}

enum QRImageReader {
    static func firstCode(in data: Data) -> String? {
        guard let image = CIImage(data: data, options: [.applyOrientationProperty: true]) else { return nil }
        let detector = CIDetector(ofType: CIDetectorTypeQRCode, context: nil,
                                  options: [CIDetectorAccuracy: CIDetectorAccuracyHigh])
        return detector?.features(in: image)
            .compactMap { ($0 as? CIQRCodeFeature)?.messageString }
            .first
    }
}

/// Camera scanner with a cancel button and a hint when camera access is unavailable.
struct QRScannerSheet: View {
    @Environment(\.dismiss) private var dismiss
    let found: (String) -> Void

    var body: some View {
        NavigationStack {
            ZStack {
                QRCodeScanner(found: found).ignoresSafeArea()
                RoundedRectangle(cornerRadius: 24)
                    .stroke(Color.mint, lineWidth: 4)
                    .frame(width: 240, height: 240)
                VStack {
                    Spacer()
                    Text("Position the QR code inside the frame")
                        .font(.subheadline.weight(.semibold))
                        .padding(.horizontal, 16).padding(.vertical, 10)
                        .background(.thinMaterial, in: Capsule())
                        .padding(.bottom, 40)
                }
            }
            .toolbar { ToolbarItem(placement: .navigationBarLeading) { Button("Cancel") { dismiss() } } }
            .toolbarBackground(.hidden, for: .navigationBar)
        }
    }
}

struct QRCodeScanner: UIViewControllerRepresentable {
    let found: (String) -> Void
    func makeUIViewController(context: Context) -> ScannerController {
        let controller = ScannerController()
        controller.onCode = found
        return controller
    }
    func updateUIViewController(_ uiViewController: ScannerController, context: Context) {}
}

final class ScannerController: UIViewController, AVCaptureMetadataOutputObjectsDelegate {
    var onCode: ((String) -> Void)?
    private let session = AVCaptureSession()
    private let preview = AVCaptureVideoPreviewLayer()
    private var used = false

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .black
        guard let camera = AVCaptureDevice.default(for: .video),
              let input = try? AVCaptureDeviceInput(device: camera),
              session.canAddInput(input) else {
            showUnavailable()
            return
        }
        session.addInput(input)
        let output = AVCaptureMetadataOutput()
        guard session.canAddOutput(output) else { showUnavailable(); return }
        session.addOutput(output)
        output.setMetadataObjectsDelegate(self, queue: .main)
        output.metadataObjectTypes = [.qr]
        preview.session = session
        preview.videoGravity = .resizeAspectFill
        view.layer.addSublayer(preview)
        DispatchQueue.global(qos: .userInitiated).async { self.session.startRunning() }
    }

    private func showUnavailable() {
        let label = UILabel()
        label.text = "Camera unavailable. Allow camera access in Settings, or import the QR code from Photos."
        label.textColor = .white
        label.numberOfLines = 0
        label.textAlignment = .center
        label.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(label)
        NSLayoutConstraint.activate([
            label.centerYAnchor.constraint(equalTo: view.centerYAnchor),
            label.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 32),
            label.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -32)
        ])
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        preview.frame = view.bounds
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        if session.isRunning {
            DispatchQueue.global(qos: .utility).async { self.session.stopRunning() }
        }
    }

    func metadataOutput(_ output: AVCaptureMetadataOutput, didOutput metadataObjects: [AVMetadataObject], from connection: AVCaptureConnection) {
        guard !used, let code = (metadataObjects.first as? AVMetadataMachineReadableCodeObject)?.stringValue else { return }
        used = true
        UINotificationFeedbackGenerator().notificationOccurred(.success)
        onCode?(code)
    }
}
