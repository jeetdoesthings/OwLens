import SwiftUI
import AVFoundation
import AVKit
import MediaPlayer
import Combine

@MainActor
final class OrientationLock: NSObject, UIApplicationDelegate, ObservableObject {
    private static let preference = "lockedInterfaceOrientation"
    @Published private(set) var lockedOrientation: UIInterfaceOrientation? = {
        let saved = UserDefaults.standard.integer(forKey: OrientationLock.preference)
        return normalized(UIInterfaceOrientation(rawValue: saved) ?? .unknown)
    }()

    static func normalized(_ orientation: UIInterfaceOrientation) -> UIInterfaceOrientation {
        switch orientation {
        case .portrait, .landscapeLeft, .landscapeRight: return orientation
        default: return .landscapeRight
        }
    }

    static func mask(for orientation: UIInterfaceOrientation?) -> UIInterfaceOrientationMask {
        switch orientation {
        case .portrait: return .portrait
        case .landscapeLeft: return .landscapeLeft
        case nil: return .allButUpsideDown
        default: return .landscapeRight
        }
    }

    func application(_ application: UIApplication,
                     supportedInterfaceOrientationsFor window: UIWindow?) -> UIInterfaceOrientationMask {
        Self.mask(for: lockedOrientation)
    }

    private var restoreUnlockAfterRecording = false

    static func recordingLockTransition(locked: UIInterfaceOrientation?,
                                        restoreUnlock: Bool,
                                        isRecording: Bool,
                                        current: UIInterfaceOrientation) -> (locked: UIInterfaceOrientation?, restoreUnlock: Bool) {
        if isRecording {
            guard locked == nil else { return (locked, restoreUnlock) }
            return (normalized(current), true)
        } else if restoreUnlock {
            return (nil, false)
        }
        return (locked, false)
    }

    func toggle() {
        guard let scene = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene })
            .first(where: { $0.activationState == .foregroundActive }) else { return }
        restoreUnlockAfterRecording = false
        if lockedOrientation == nil {
            lock(scene)
        } else {
            lockedOrientation = nil
            scene.keyWindow?.rootViewController?.setNeedsUpdateOfSupportedInterfaceOrientations()
        }
    }

    func setRecording(_ isRecording: Bool) {
        guard let scene = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }).first else { return }
        let next = Self.recordingLockTransition(
            locked: lockedOrientation,
            restoreUnlock: restoreUnlockAfterRecording,
            isRecording: isRecording,
            current: scene.effectiveGeometry.interfaceOrientation
        )
        guard next.locked != lockedOrientation || next.restoreUnlock != restoreUnlockAfterRecording else { return }
        restoreUnlockAfterRecording = next.restoreUnlock
        lockedOrientation = next.locked
        scene.keyWindow?.rootViewController?.setNeedsUpdateOfSupportedInterfaceOrientations()
    }

    func lockOnExit() {
        guard lockedOrientation == nil || restoreUnlockAfterRecording,
              let scene = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }).first
        else { return }
        restoreUnlockAfterRecording = false
        lock(scene)
    }

    private func lock(_ scene: UIWindowScene) {
        let orientation = Self.normalized(scene.effectiveGeometry.interfaceOrientation)
        UserDefaults.standard.set(orientation.rawValue, forKey: Self.preference)
        lockedOrientation = orientation
        scene.keyWindow?.rootViewController?.setNeedsUpdateOfSupportedInterfaceOrientations()
    }
}

@main
struct OwLensApp: App {
    @UIApplicationDelegateAdaptor(OrientationLock.self) private var orientationLock
    @Environment(\.scenePhase) private var scenePhase

    var body: some Scene {
        WindowGroup {
            #if DEBUG
            if ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil {
                Color.black
            } else {
                RootView()
            }
            #else
            RootView()
            #endif
        }
        .onChange(of: scenePhase) { _, phase in
            if phase == .background { orientationLock.lockOnExit() }
        }
    }
}

/// Root container managing camera lifecycle, overlays, gestures, and permissions.
struct RootView: View {
    @EnvironmentObject private var orientationLock: OrientationLock
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @StateObject private var viewModel = CameraViewModel()
    @State private var permissionDenied = false
    @State private var showSilentModeWarning = false
    var body: some View {
        ZStack {
            // Hardware Volume Button & Camera Control Shutter Interception (active only after camera is ready)
            if viewModel.isCameraReady {
                HardwareShutterInteractionView {
                    viewModel.toggleRecording()
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .allowsHitTesting(false)
            }

            if permissionDenied {
                permissionDeniedView
            } else if viewModel.isDeviceUnsupportedForLog {
                unsupportedView
            } else if let pipeline = viewModel.metalPipeline, viewModel.isCameraReady {
                GeometryReader { screen in
                    let portrait = screen.size.height > screen.size.width
                    let size = screen.size
                    // Rotate the complete sensor-space view, including its local
                    // tap/hold coordinates, grid, focus reticle and tally.
                    ZStack {
                        GeometryReader { geo in
                            let videoRect = aspectFitRect(in: geo.size, aspect: viewModel.selectedFormat.aspectRatio)

                            ZStack {
                                // Metal Pipeline Preview (Bayer RAW -> Demosaic -> Rec.709/Log preview + Overlays)
                                CameraPreviewView(
                                    metalPipeline: pipeline,
                                    previewFeed: viewModel.previewFeed,
                                    showClipping: $viewModel.showClipping,
                                    showFocusPeaking: $viewModel.showFocusPeaking,
                                    showDisplayLUT: viewModel.showDisplayLUT,
                                    previewLUT: viewModel.activePreviewLUT,
                                    lutIntensity: viewModel.lutIntensity,
                                    overlayOnly: false,
                                    onFocusHold: viewModel.canPullFocus ? { location in
                                        guard videoRect.contains(location), videoRect.width > 0, videoRect.height > 0 else { return }
                                        viewModel.refocusOnce(CGPoint(
                                            x: (location.x - videoRect.minX) / videoRect.width,
                                            y: (location.y - videoRect.minY) / videoRect.height))
                                    } : nil
                                )
                                .allowsHitTesting(true)

                                // Rule of Thirds Grid & Spirit Level
                                GridLevelOverlay(
                                    showGrid: viewModel.showGrid,
                                    showLevel: !portrait && viewModel.showLevel,
                                    videoAspect: viewModel.selectedFormat.aspectRatio,
                                    levelMonitor: viewModel.levelMonitor
                                )

                                .allowsHitTesting(false)

                                if let point = viewModel.refocusPoint {
                                    RoundedRectangle(cornerRadius: 5)
                                        .stroke(Color.yellow, lineWidth: 1.5)
                                        .frame(width: 46, height: 46)
                                        .shadow(radius: 2)
                                        .position(x: videoRect.minX + point.x * videoRect.width,
                                                  y: videoRect.minY + point.y * videoRect.height)
                                        .allowsHitTesting(false)
                                }

                                // Red Recording Tally Frame
                                if viewModel.isRecording {
                                    RoundedRectangle(cornerRadius: 3, style: .continuous)
                                        .strokeBorder(OwLensTheme.recordingRed, lineWidth: 1.5)
                                        .frame(width: videoRect.width, height: videoRect.height)
                                        .position(x: videoRect.midX, y: videoRect.midY)
                                        .allowsHitTesting(false)
                                        .transition(.opacity)
                                }

                            }
                            .contentShape(Rectangle())
                            .onTapGesture(coordinateSpace: .local) { location in
                                if viewModel.activePanel != nil {
                                    viewModel.activePanel = nil
                                    return
                                }
                                if viewModel.zoomMonitor.isSwitcherExpanded || viewModel.zoomMonitor.isWheelActive {
                                    withAnimation(.spring(response: 0.28, dampingFraction: 0.84)) {
                                        viewModel.zoomMonitor.hideWheelAndSwitcher()
                                    }
                                    return
                                }
                                guard !viewModel.isRecording, viewModel.pullingTo == nil,
                                      videoRect.contains(location), videoRect.width > 0, videoRect.height > 0 else { return }
                                viewModel.refocusOnce(CGPoint(
                                    x: (location.x - videoRect.minX) / videoRect.width,
                                    y: (location.y - videoRect.minY) / videoRect.height))
                            }
                            .simultaneousGesture(
                                MagnificationGesture()
                                    .onChanged { scale in
                                        viewModel.handlePinchChanged(scale: scale)
                                    }
                                    .onEnded { _ in
                                        viewModel.handlePinchEnded()
                                    }
                            )
                        }
                        .frame(width: portrait ? size.height : size.width,
                               height: portrait ? size.width : size.height)
                        .rotationEffect(.degrees(portrait ? 90 : 0))
                        .frame(width: size.width, height: size.height)

                        if portrait && viewModel.showLevel {
                            GridLevelOverlay(showGrid: false, showLevel: true,
                                             videoAspect: 1 / viewModel.selectedFormat.aspectRatio,
                                             levelMonitor: viewModel.levelMonitor)
                            .allowsHitTesting(false)
                        }
                        ControlsView(viewModel: viewModel, portrait: portrait)
                    }
                }
                .ignoresSafeArea()

            } else if viewModel.metalPipeline == nil {
                metalUnavailableView
            } else if let error = viewModel.cameraFailureMessage ?? viewModel.errorMessage {
                VStack(spacing: 16) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.largeTitle)
                        .foregroundColor(OwLensTheme.amberWarning)
                    Text("Camera unavailable")
                        .font(.appFont(.semiBold, size: 20))
                        .foregroundColor(.white)
                    Text(error)
                        .font(.appFont(.regular, size: 13))
                        .foregroundColor(OwLensTheme.textSecondary)
                        .multilineTextAlignment(.center)
                    if let saveError = viewModel.errorMessage, saveError != error {
                        Text(saveError)
                            .font(.appFont(.regular, size: 12))
                            .foregroundColor(OwLensTheme.textSecondary)
                            .multilineTextAlignment(.center)
                    }
                    Button(viewModel.isSaving ? "Saving…" : "Retry") { requestCameraPermission() }
                        .foregroundColor(.white)
                        .padding(.horizontal, 18)
                        .padding(.vertical, 9)
                        .glassPill()
                        .buttonStyle(.plain)
                        .disabled(viewModel.isSaving)
                }
                .padding(32)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(Color.black)
            } else {
                // Background loading placeholder
                Color.black.ignoresSafeArea()
            }

            // Silent Mode Advisory Banner
            if showSilentModeWarning {
                VStack {
                    Spacer()
                    HStack(spacing: 8) {
                        Image(systemName: "bell.slash.fill")
                            .font(.system(size: 11, weight: .medium))
                        Text("Mute device for silent recording shutter")
                            .font(.appFont(.regular, size: 12))
                        Button {
                            withAnimation {
                                showSilentModeWarning = false
                            }
                        } label: {
                            Image(systemName: "xmark")
                                .font(.system(size: 10, weight: .bold))
                                .foregroundColor(OwLensTheme.textSecondary)
                                .padding(4)
                        }
                        .buttonStyle(.plain)
                    }
                    .foregroundColor(OwLensTheme.textPrimary)
                    .padding(.vertical, 8)
                    .padding(.horizontal, 14)
                    .glassPanel(cornerRadius: OwLensTheme.radiusCard, border: OwLensTheme.glassBorderActive, background: OwLensTheme.glassBaseHeavy)
                    .padding(.bottom, 72)
                }
                .transition(.move(edge: .bottom).combined(with: .opacity))
                .zIndex(5)
            }
        }
        .transaction { transaction in
            if reduceMotion {
                transaction.animation = nil
                transaction.disablesAnimations = true
            }
        }
        .preferredColorScheme(.dark)
        .statusBarHidden()
        .persistentSystemOverlays(.hidden)
        .onAppear {
            requestCameraPermission()
            if !viewModel.captureController.isShutterSoundSuppressionSupported {
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) {
                    withAnimation {
                        showSilentModeWarning = true
                    }
                    DispatchQueue.main.asyncAfter(deadline: .now() + 4.0) {
                        withAnimation {
                            showSilentModeWarning = false
                        }
                    }
                }
            }
        }
        #if DEBUG
        .task {
            guard ProcessInfo.processInfo.arguments.contains("-OwLensLiveCopyTest") else { return }
            await runLiveCopyTest()
        }
        #endif
        .onDisappear {
            viewModel.teardownCamera()
        }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.didBecomeActiveNotification)) { _ in
            if permissionDenied { requestCameraPermission() }
        }
        .onChange(of: viewModel.isRecording || viewModel.isSaving) { _, busy in
            orientationLock.setRecording(busy)
        }
    }

    #if DEBUG
    /// Explicit device-only launch argument. One bounded recording using normal camera and save paths.
    @MainActor
    private func runLiveCopyTest() async {
        let args = ProcessInfo.processInfo.arguments
        let method: String
        if args.contains("-OwLensInterleave") { method = "interleaved" }
        else if args.contains("-OwLensCombinedExperiment") { method = "combined" }
        else if args.contains("-OwLensCPUCopy") { method = "cpu" }
        else if args.contains("-OwLensTestDefaults") { method = "defaults" }
        else { method = "gpu" }
        print("[LiveCopyTest] BEGIN method=\(method)")
        for _ in 0..<120 {
            guard !Task.isCancelled else { return }
            if viewModel.isCameraReady && !viewModel.isSwitchingLens && !viewModel.isSwitchingMic && !viewModel.isSaving { break }
            try? await Task.sleep(for: .milliseconds(250))
        }
        guard viewModel.isCameraReady, !viewModel.isRecording, !viewModel.isSaving, !Task.isCancelled else {
            print("[LiveCopyTest] ABORT camera not ready"); return
        }
        let requestedLens: AVCaptureDevice.DeviceType = args.contains("-OwLensTestUltrawide") ? .builtInUltraWideCamera : (args.contains("-OwLensTestTelephoto") ? .builtInTelephotoCamera : .builtInWideAngleCamera)
        guard !viewModel.isSwitchingLens, !viewModel.isSwitchingMic else {
            print("[LiveCopyTest] ABORT camera graph still changing"); return
        }
        if viewModel.selectedLens?.deviceType != requestedLens {
            guard !viewModel.controlsLocked, let lens = viewModel.availableLenses.first(where: { $0.deviceType == requestedLens }) else {
                print("[LiveCopyTest] ABORT test lens unavailable or locked"); return
            }
            viewModel.selectedLens = lens
            for _ in 0..<120 {
                guard !Task.isCancelled else { return }
                if !viewModel.isSwitchingLens && viewModel.captureController.currentLensUniqueID == lens.uniqueID { break }
                try? await Task.sleep(for: .milliseconds(250))
            }
            guard !viewModel.isSwitchingLens, viewModel.captureController.currentLensUniqueID == lens.uniqueID else {
                print("[LiveCopyTest] ABORT test lens switch failed"); return
            }
        }
        viewModel.configureRecordingBenchmark(args)
        // Allow the asynchronous preset, frame duration and exposure changes to settle.
        let target = CMTime(value: 1, timescale: 24)
        var consecutiveLocks = 0
        for _ in 0..<30 {
            try? await Task.sleep(for: .milliseconds(100))
            guard !Task.isCancelled else { return }
            if let camera = viewModel.captureController.activeDevice, camera.deviceType == requestedLens,
               camera.activeVideoMinFrameDuration == target, camera.activeVideoMaxFrameDuration == target {
                consecutiveLocks += 1
            } else {
                consecutiveLocks = 0
            }
        }
        guard consecutiveLocks >= 10, !viewModel.isRecording, UIApplication.shared.applicationState == .active else {
            print("[LiveCopyTest] ABORT inactive or unstable 24 fps lock")
            return
        }
        if args.contains("-OwLensTestNative"), viewModel.selectedFormat != .gate4K {
            print("[LiveCopyTest] ABORT native output unavailable")
            return
        }
        print("[LiveCopyTest] confirmed 24 fps lock")
        let sustained = args.contains("-OwLensSustainedTest")
        guard viewModel.captureController.activeDevice?.deviceType == requestedLens,
              !viewModel.isSwitchingLens, !viewModel.isSwitchingMic else {
            print("[LiveCopyTest] ABORT wrong lens or unsettled graph"); return
        }
        let guarded = sustained || args.contains("-OwLensGuardedTest")
        let seconds = sustained ? 61 : (guarded ? 20 : 10)
        viewModel.updateStorageEstimate()
        guard viewModel.remainingRecordSeconds >= seconds + 2 else {
            print("[LiveCopyTest] ABORT insufficient space for full test"); return
        }
        if guarded && ProcessInfo.processInfo.thermalState.rawValue > ProcessInfo.ThermalState.fair.rawValue {
            print("[LiveCopyTest] ABORT thermal=\(ProcessInfo.processInfo.thermalState.rawValue)"); return
        }
        await viewModel.startRecording()
        guard viewModel.isRecording else {
            let session = viewModel.captureController.session
            print("[LiveCopyTest] ABORT start failed running=\(session.isRunning) interrupted=\(session.isInterrupted) active=\(viewModel.isAppActive) error=\(viewModel.errorMessage ?? "none")")
            return
        }
        print("[LiveCopyTest] RECORDING method=\(method)")
        for _ in 0..<seconds {
            try? await Task.sleep(for: .seconds(1))
            if Task.isCancelled || !viewModel.isRecording { break }
            if guarded && ProcessInfo.processInfo.thermalState.rawValue > ProcessInfo.ThermalState.fair.rawValue {
                print("[LiveCopyTest] STOP thermal=\(ProcessInfo.processInfo.thermalState.rawValue)"); break
            }
        }
        if viewModel.isRecording { viewModel.stopRecording() }
        for _ in 0..<240 {
            if !viewModel.isSaving { break }
            try? await Task.sleep(for: .milliseconds(250))
        }
        print("[LiveCopyTest] END method=\(method) saving=\(viewModel.isSaving)")
    }
    #endif

    // MARK: - Aspect Fit Helper

    private func aspectFitRect(in size: CGSize, aspect: CGFloat) -> CGRect {
        guard size.width > 0, size.height > 0, aspect > 0 else {
            return CGRect(origin: .zero, size: size)
        }
        let viewAspect = size.width / size.height
        if aspect > viewAspect {
            let h = size.width / aspect
            return CGRect(x: 0, y: (size.height - h) / 2, width: size.width, height: h)
        } else {
            let w = size.height * aspect
            return CGRect(x: (size.width - w) / 2, y: 0, width: w, height: size.height)
        }
    }

    // MARK: - Permission Logic

    private var permissionDeniedView: some View {
        VStack(spacing: 16) {
            Image(systemName: "camera.fill")
                .font(.system(size: 40))
                .foregroundColor(OwLensTheme.textMuted)
            Text("Camera Access Required")
                .font(.appFont(.semiBold, size: 20))
                .foregroundColor(.white)
            Text("OwLens requires camera permission to capture uncompressed Bayer RAW sensor streams.")
                .font(.appFont(.regular, size: 13))
                .foregroundColor(OwLensTheme.textSecondary)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 40)

            Button {
                if let url = URL(string: UIApplication.openSettingsURLString) {
                    UIApplication.shared.open(url)
                }
            } label: {
                Text("Open Settings")
                    .font(.appFont(.semiBold, size: 13))
                    .foregroundColor(.white)
                    .padding(.horizontal, 18)
                    .padding(.vertical, 9)
                    .glassPill()
            }
            .buttonStyle(.plain)
            .padding(.top, 4)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color.black)
    }

    private var unsupportedView: some View {
        VStack(spacing: 16) {
            Image(systemName: "xmark.circle.fill")
                .font(.system(size: 44))
                .foregroundColor(OwLensTheme.recordingRed)
            Text("Device Not Supported for Log")
                .font(.appFont(.semiBold, size: 20))
                .foregroundColor(.white)
            Text("Bayer RAW stills are required. This iPhone model does not expose a Bayer RAW sensor stream, so Log recording is unavailable.")
                .font(.appFont(.regular, size: 13))
                .foregroundColor(OwLensTheme.textSecondary)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 36)
            if let caps = viewModel.capabilities {
                Text("\(caps.marketingName) · \(caps.machineIdentifier) · \(caps.chipTier.rawValue)")
                    .font(.appMono(.regular, size: 11))
                    .foregroundColor(OwLensTheme.textMuted)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color.black)
    }

    private var metalUnavailableView: some View {
        VStack(spacing: 12) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.largeTitle)
                .foregroundColor(OwLensTheme.amberWarning)
            Text("Metal GPU Pipeline Unavailable")
                .font(.appFont(.semiBold, size: 20))
                .foregroundColor(.white)
            Text("OwLens requires a physical device with Apple Silicon GPU support.")
                .font(.appFont(.regular, size: 13))
                .foregroundColor(OwLensTheme.textSecondary)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color.black)
    }

    private func requestCameraPermission() {
        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .authorized:
            permissionDenied = false
            viewModel.setupCamera()
        case .notDetermined:
            AVCaptureDevice.requestAccess(for: .video) { granted in
                Task { @MainActor in
                    if granted {
                        permissionDenied = false
                        viewModel.setupCamera()
                    } else {
                        permissionDenied = true
                    }
                }
            }
        default:
            permissionDenied = true
        }
    }
}

// MARK: - Hardware Shutter Interception (Volume Buttons & Camera Control)

/// Captures physical volume button presses (Volume Up / Down) and Camera Control events to trigger recording.
/// Uses native AVCaptureEventInteraction (iOS 17.2+) with an off-screen MPVolumeView to suppress the system volume HUD.
struct HardwareShutterInteractionView: UIViewRepresentable {
    let onTrigger: () -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(onTrigger: onTrigger)
    }

    func makeUIView(context: Context) -> UIView {
        let view = UIView(frame: .zero)

        // 1. Off-screen MPVolumeView suppresses the iOS system volume HUD popup
        let volumeView = MPVolumeView(frame: CGRect(x: -1000, y: -1000, width: 1, height: 1))
        volumeView.alpha = 0.0001
        volumeView.clipsToBounds = true
        view.addSubview(volumeView)

        // 2. AVCaptureEventInteraction for native hardware button handling (iOS 17.2+)
        if #available(iOS 17.2, *) {
            let interaction = AVCaptureEventInteraction(primary: { [weak coordinator = context.coordinator] event in
                if event.phase == .ended {
                    coordinator?.triggerAction()
                }
            }, secondary: { [weak coordinator = context.coordinator] event in
                if event.phase == .ended {
                    coordinator?.triggerAction()
                }
            })
            view.addInteraction(interaction)
        }

        return view
    }

    func updateUIView(_ uiView: UIView, context: Context) {
        context.coordinator.onTrigger = onTrigger
    }

    final class Coordinator: NSObject {
        var onTrigger: () -> Void
        private var viewAttachedTime: CFTimeInterval = 0
        private var lastTriggerTime: CFTimeInterval = 0

        init(onTrigger: @escaping () -> Void) {
            self.onTrigger = onTrigger
            self.viewAttachedTime = CACurrentMediaTime()
        }

        func triggerAction() {
            let now = CACurrentMediaTime()
            // Ignore any hardware button events during initial view/hardware stabilization window (2.0s)
            guard now - viewAttachedTime > 2.0 else {
                print("[HardwareShutter] Ignored shutter event during launch stabilization (age: \(now - viewAttachedTime)s)")
                return
            }
            guard now - lastTriggerTime > 0.4 else { return }
            lastTriggerTime = now
            DispatchQueue.main.async { [weak self] in
                self?.onTrigger()
            }
        }
    }
}
