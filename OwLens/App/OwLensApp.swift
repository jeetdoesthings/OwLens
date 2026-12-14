import SwiftUI
import AVFoundation
import AVKit
import MediaPlayer
import Combine

@main
struct OwLensApp: App {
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
    }
}

/// Root container managing camera lifecycle, overlays, gestures, and permissions.
struct RootView: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @StateObject private var viewModel = CameraViewModel()
    @State private var permissionDenied = false
    @State private var showSilentModeWarning = false
    @State private var tapFocusPoint: CGPoint? = nil
    @State private var focusReticleWorkItem: DispatchWorkItem? = nil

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
                            overlayOnly: false,
                            targetFPS: viewModel.selectedFPS.rawValue
                        )
                        .allowsHitTesting(true)
                        .ignoresSafeArea()

                        // Rule of Thirds Grid & Spirit Level
                        GridLevelOverlay(
                            showGrid: viewModel.showGrid,
                            showLevel: viewModel.showLevel,
                            videoAspect: viewModel.selectedFormat.aspectRatio,
                            levelMonitor: viewModel.levelMonitor
                        )
                        .ignoresSafeArea()

                        // Red Recording Tally Frame
                        if viewModel.isRecording {
                            RoundedRectangle(cornerRadius: 3, style: .continuous)
                                .strokeBorder(OwLensTheme.recordingRed, lineWidth: 1.5)
                                .frame(width: videoRect.width, height: videoRect.height)
                                .position(x: videoRect.midX, y: videoRect.midY)
                                .allowsHitTesting(false)
                                .transition(.opacity)
                        }

                        // Tap-to-Focus Reticle
                        if let focusPt = tapFocusPoint {
                            cinemaFocusReticle
                                .position(focusPt)
                                .transition(.opacity)
                                .allowsHitTesting(false)
                        }
                    }
                    .contentShape(Rectangle())
                    .onTapGesture(count: 1, coordinateSpace: .local) { loc in
                        if let panel = viewModel.activePanel {
                            // DrawerLayer owns the transition. Avoid animating the whole HUD.
                            viewModel.activePanel = nil
                            // In the AF drawer, the advertised tap-to-focus action works
                            // immediately rather than requiring a second tap.
                            guard panel == .focus, viewModel.isAutoFocus else { return }
                        }
                        if viewModel.zoomMonitor.isSwitcherExpanded || viewModel.zoomMonitor.isWheelActive {
                            withAnimation(.spring(response: 0.28, dampingFraction: 0.84)) {
                                viewModel.zoomMonitor.hideWheelAndSwitcher()
                            }
                            return
                        }
                        guard videoRect.contains(loc), viewModel.canTapToFocus else { return }
                        let nx = (loc.x - videoRect.minX) / videoRect.width
                        let ny = (loc.y - videoRect.minY) / videoRect.height

                        let interfaceOrientation = viewModel.viewfinderOrientation

                        let clampedPoint = viewModel.sensorFocusPoint(
                            normalized: CGPoint(x: nx, y: ny), orientation: interfaceOrientation)

                        Haptics.impact(.medium)
                        viewModel.setFocusPoint(clampedPoint, lock: true)

                        tapFocusPoint = loc
                        focusReticleWorkItem?.cancel()

                        let work = DispatchWorkItem {
                            withAnimation(.easeOut(duration: 0.25)) {
                                tapFocusPoint = nil
                            }
                            focusReticleWorkItem = nil
                        }
                        focusReticleWorkItem = work
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.9, execute: work)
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
                .ignoresSafeArea()

                // Interactive HUD Controls & Panels (docked to edges on iPad and iPhone)
                ControlsView(viewModel: viewModel)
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
            focusReticleWorkItem?.cancel()
            focusReticleWorkItem = nil
            tapFocusPoint = nil
            viewModel.teardownCamera()
        }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.didBecomeActiveNotification)) { _ in
            if permissionDenied { requestCameraPermission() }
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
        print("[LiveCopyTest] confirmed 24 fps lock")
        let sustained = args.contains("-OwLensSustainedTest")
        guard viewModel.captureController.activeDevice?.deviceType == requestedLens,
              !viewModel.isSwitchingLens, !viewModel.isSwitchingMic else {
            print("[LiveCopyTest] ABORT wrong lens or unsettled graph"); return
        }
        let guarded = sustained || args.contains("-OwLensGuardedTest")
        let seconds = sustained ? 60 : (guarded ? 20 : 10)
        viewModel.updateStorageEstimate()
        guard viewModel.remainingRecordSeconds >= seconds + 2 else {
            print("[LiveCopyTest] ABORT insufficient space for full test"); return
        }
        if guarded && ProcessInfo.processInfo.thermalState.rawValue > ProcessInfo.ThermalState.fair.rawValue {
            print("[LiveCopyTest] ABORT thermal=\(ProcessInfo.processInfo.thermalState.rawValue)"); return
        }
        viewModel.startRecording()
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

    // MARK: - Focus Reticle View

    private var falseColorLegend: some View {
        let bands: [(String, Color)] = [
            ("<5", Color(red: 0.38, green: 0.10, blue: 0.65)),
            ("5–15", Color(red: 0.10, green: 0.35, blue: 0.95)),
            ("15–40", .gray),
            ("40–50", Color(red: 0.10, green: 0.80, blue: 0.35)),
            ("50–60", Color(red: 0.95, green: 0.42, blue: 0.70)),
            ("60–80", .gray),
            ("80–95", Color(red: 1, green: 0.85, blue: 0.08)),
            ("95+", Color(red: 1, green: 0.12, blue: 0.12))
        ]
        return HStack(spacing: 5) {
            Text(viewModel.showDisplayLUT ? "709 IRE" : "LOG IRE")
                .font(.appMono(.bold, size: 8))
            ForEach(bands, id: \.0) { band in
                VStack(spacing: 2) {
                    RoundedRectangle(cornerRadius: 1).fill(band.1).frame(width: 24, height: 5)
                    Text(band.0).font(.appMono(.medium, size: 7))
                }
            }
        }
        .foregroundColor(.white)
        .padding(5)
        .background(.black.opacity(0.75), in: RoundedRectangle(cornerRadius: 4))
        .accessibilityLabel("False color exposure scale")
    }

    private var cinemaFocusReticle: some View {
        let reticleColor = Color.white
        let bracketLen: CGFloat = 8
        let size: CGFloat = 46

        return ZStack {
            // 4 Corner brackets with drop shadow
            Path { path in
                // Top-Left
                path.move(to: CGPoint(x: 0, y: bracketLen))
                path.addLine(to: CGPoint(x: 0, y: 0))
                path.addLine(to: CGPoint(x: bracketLen, y: 0))

                // Top-Right
                path.move(to: CGPoint(x: size - bracketLen, y: 0))
                path.addLine(to: CGPoint(x: size, y: 0))
                path.addLine(to: CGPoint(x: size, y: bracketLen))

                // Bottom-Left
                path.move(to: CGPoint(x: 0, y: size - bracketLen))
                path.addLine(to: CGPoint(x: 0, y: size))
                path.addLine(to: CGPoint(x: bracketLen, y: size))

                // Bottom-Right
                path.move(to: CGPoint(x: size - bracketLen, y: size))
                path.addLine(to: CGPoint(x: size, y: size))
                path.addLine(to: CGPoint(x: size, y: size - bracketLen))
            }
            .stroke(reticleColor, lineWidth: 1.25)
            .shadow(color: .black.opacity(0.8), radius: 1.5, x: 0, y: 0.5)
            .frame(width: size, height: size)

            // AF LOCK badge illuminated in White
            Text("LOCK")
                .font(.appMono(.bold, size: 7.5))
                .foregroundColor(.black)
                .padding(.horizontal, 4.5)
                .padding(.vertical, 1.5)
                .background(Color.white)
                .clipShape(RoundedRectangle(cornerRadius: 2.5, style: .continuous))
                .shadow(color: .black.opacity(0.6), radius: 1.5, x: 0, y: 0.5)
                .offset(y: -size / 2 - 10)
        }
    }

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
