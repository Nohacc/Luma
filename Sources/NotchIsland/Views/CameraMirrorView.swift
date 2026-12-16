import AppKit
@preconcurrency import AVFoundation
import Observation
import SwiftUI

private final class CameraSessionRunner: @unchecked Sendable {
    let session = AVCaptureSession()
    private let queue = DispatchQueue(label: "com.nohacc.Luma.camera", qos: .userInitiated)

    func start(completion: @escaping @Sendable (Bool) -> Void) {
        queue.async { [self] in
            guard let device = Self.findFrontCamera() else {
                completion(false)
                return
            }

            session.beginConfiguration()
            for existing in session.inputs {
                session.removeInput(existing)
            }
            if session.canSetSessionPreset(.hd1280x720) {
                session.sessionPreset = .hd1280x720
            } else if session.canSetSessionPreset(.medium) {
                session.sessionPreset = .medium
            }

            do {
                let input = try AVCaptureDeviceInput(device: device)
                if session.canAddInput(input) {
                    session.addInput(input)
                }
            } catch {
                session.commitConfiguration()
                completion(false)
                return
            }
            session.commitConfiguration()

            if !session.isRunning {
                session.startRunning()
            }
            completion(true)
        }
    }

    func stop() {
        queue.async { [self] in
            if session.isRunning {
                session.stopRunning()
            }
            // Release camera input so macOS turns off the green camera LED immediately
            session.beginConfiguration()
            for input in session.inputs {
                session.removeInput(input)
            }
            session.commitConfiguration()
        }
    }

    private static func findFrontCamera() -> AVCaptureDevice? {
        if let builtIn = AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .front) {
            return builtIn
        }
        return AVCaptureDevice.default(for: .video)
    }
}

@MainActor
@Observable
final class CameraMirrorManager {
    static let shared = CameraMirrorManager()

    enum AuthState: Equatable {
        case idle
        case requesting
        case authorized
        case denied
        case unavailable
    }

    var authState: AuthState = .idle
    var isRunning: Bool = false
    var isMirrored: Bool = true
    var isWarmingUp: Bool = false

    private let runner = CameraSessionRunner()
    var session: AVCaptureSession { runner.session }

    private init() {}

    func start() {
        let status = AVCaptureDevice.authorizationStatus(for: .video)
        switch status {
        case .authorized:
            authState = .authorized
            startSessionAsync()
        case .notDetermined:
            authState = .requesting
            AVCaptureDevice.requestAccess(for: .video) { granted in
                Task { @MainActor in
                    if granted {
                        self.authState = .authorized
                        if NotchViewModel.shared.isCameraMirrorOpen {
                            self.startSessionAsync()
                        }
                    } else {
                        self.authState = .denied
                    }
                }
            }
        case .denied, .restricted:
            authState = .denied
        @unknown default:
            authState = .unavailable
        }
    }

    func stop() {
        isWarmingUp = false
        isRunning = false
        runner.stop()
    }

    func openPrivacySettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Camera") {
            NSWorkspace.shared.open(url)
        }
    }

    private func startSessionAsync() {
        guard !isRunning else { return }
        isWarmingUp = true

        runner.start { ok in
            Task { @MainActor in
                if !ok {
                    self.authState = .unavailable
                    self.isWarmingUp = false
                    self.isRunning = false
                } else if !NotchViewModel.shared.isCameraMirrorOpen {
                    self.stop()
                } else {
                    self.isRunning = true
                    self.isWarmingUp = false
                }
            }
        }
    }
}

private final class CameraPreviewHostView: NSView {
    let previewLayer: AVCaptureVideoPreviewLayer
    var isMirrored: Bool = true {
        didSet { updateMirrorTransform() }
    }

    init(session: AVCaptureSession, isMirrored: Bool) {
        self.previewLayer = AVCaptureVideoPreviewLayer(session: session)
        self.isMirrored = isMirrored
        super.init(frame: .zero)
        clipsToBounds = true
        wantsLayer = true
        layer?.masksToBounds = true
        layer?.cornerRadius = 16
        layer?.backgroundColor = NSColor.black.cgColor
        previewLayer.masksToBounds = true
        previewLayer.videoGravity = .resizeAspectFill
        layer?.addSublayer(previewLayer)
        updateMirrorTransform()
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        nil
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        previewLayer.frame = bounds
        updateMirrorTransform()
        CATransaction.commit()
    }

    private func updateMirrorTransform() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        if isMirrored {
            previewLayer.setAffineTransform(CGAffineTransform(scaleX: -1, y: 1))
        } else {
            previewLayer.setAffineTransform(.identity)
        }
        CATransaction.commit()
    }
}

struct CameraPreviewRepresentable: NSViewRepresentable {
    var session: AVCaptureSession
    var isMirrored: Bool

    func makeNSView(context: Context) -> NSView {
        CameraPreviewHostView(session: session, isMirrored: isMirrored)
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        if let host = nsView as? CameraPreviewHostView {
            host.isMirrored = isMirrored
        }
    }
}

struct CameraMirrorView: View {
    var camera: CameraMirrorManager
    var onClose: () -> Void

    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .fill(Color.black.opacity(0.65))

            switch camera.authState {
            case .authorized:
                CameraPreviewRepresentable(session: camera.session, isMirrored: camera.isMirrored)
                    .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
                    .opacity(camera.isRunning ? 1 : 0.01)
                    .animation(.easeOut(duration: 0.22), value: camera.isRunning)

                if camera.isWarmingUp || !camera.isRunning {
                    VStack(spacing: 8) {
                        ProgressView()
                            .controlSize(.small)
                            .tint(.white)
                        Text("Đang bật camera trước...")
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(.white.opacity(0.72))
                    }
                }

            case .requesting, .idle:
                VStack(spacing: 8) {
                    ProgressView()
                        .controlSize(.small)
                        .tint(.white)
                    Text("Đang xin quyền truy cập Camera...")
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(.white.opacity(0.8))
                }

            case .denied:
                VStack(spacing: 8) {
                    Image(systemName: "video.slash.fill")
                        .font(.system(size: 22))
                        .foregroundStyle(.orange)
                    Text("Luma chưa được cấp quyền Camera")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(.white)
                    Text("Bật quyền Camera cho Luma trong Cài đặt hệ thống để soi gương nhanh.")
                        .font(.system(size: 10.5))
                        .foregroundStyle(.white.opacity(0.65))
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 24)
                    Button("Mở Cài đặt Camera") {
                        camera.openPrivacySettings()
                    }
                    .buttonStyle(.plain)
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.black)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 5)
                    .background(Color.white, in: Capsule())
                }

            case .unavailable:
                VStack(spacing: 6) {
                    Image(systemName: "camera.metering.unknown")
                        .font(.system(size: 22))
                        .foregroundStyle(.white.opacity(0.65))
                    Text("Không tìm thấy camera trước")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(.white)
                }
            }

            // Crisp floating overlay badges (top-left LIVE indicator + top-right mirror/close controls)
            VStack {
                HStack(spacing: 6) {
                    HStack(spacing: 5) {
                        Circle()
                            .fill(camera.isRunning ? Color.green : Color.orange)
                            .frame(width: 6.5, height: 6.5)
                        Text(camera.isMirrored ? "Soi gương" : "Camera gốc")
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(.white)
                    }
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .background(.ultraThinMaterial, in: Capsule())
                    .overlay(Capsule().stroke(Color.white.opacity(0.22), lineWidth: 0.6))

                    Spacer()

                    Button {
                        withAnimation(.easeInOut(duration: 0.16)) {
                            camera.isMirrored.toggle()
                        }
                    } label: {
                        Image(systemName: "arrow.left.and.right.righttriangle.left.righttriangle.right")
                            .font(.system(size: 10.5, weight: .semibold))
                            .foregroundStyle(.white)
                            .frame(width: 26, height: 24)
                            .background(.ultraThinMaterial, in: Capsule())
                            .overlay(Capsule().stroke(Color.white.opacity(0.22), lineWidth: 0.6))
                    }
                    .buttonStyle(.plain)
                    .help(camera.isMirrored ? "Đang lật gương · Bấm để xem góc gốc" : "Đang xem góc gốc · Bấm để lật gương")

                    Button(action: onClose) {
                        Image(systemName: "xmark")
                            .font(.system(size: 10, weight: .bold))
                            .foregroundStyle(.white)
                            .frame(width: 24, height: 24)
                            .background(Color.black.opacity(0.45), in: Circle())
                            .overlay(Circle().stroke(Color.white.opacity(0.22), lineWidth: 0.6))
                    }
                    .buttonStyle(.plain)
                    .help("Tắt camera")
                }
                .padding(8)
                Spacer()
            }
        }
        .overlay(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .stroke(
                    LinearGradient(
                        colors: [Color.white.opacity(0.32), Color.white.opacity(0.08)],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    ),
                    lineWidth: 0.85
                )
        )
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}
