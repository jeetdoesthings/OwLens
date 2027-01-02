import SwiftUI
import AVFoundation

/// Cinema-camera HUD layered over the live viewfinder.
/// Monochromatic redesign: every element earns its pixel.
struct ControlsView: View {
    @ObservedObject var viewModel: CameraViewModel
    let portrait: Bool
    @EnvironmentObject private var orientationLock: OrientationLock
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var encodingDropdown: EncodingField?
    @State private var lutDropdown: LUTDropdownField?

    // Every floating window uses the same motion, without animating HUD layout.
    private func windowMotion(isPresented: Bool) -> Animation? {
        guard !reduceMotion else { return nil }
        return isPresented
            ? .smooth(duration: 0.26, extraBounce: 0)
            : .easeIn(duration: 0.18)
    }

    private var windowTransition: AnyTransition {
        // Fixed travel distance prevents taller menus from animating differently.
        reduceMotion ? .identity : .offset(y: 36).combined(with: .opacity)
    }

    var body: some View {
        GeometryReader { geo in
            ZStack {
                if portrait {
                    portraitHUD(in: geo)
                } else {
                    // Lens Switcher & Circular Zoom Wheel (Underneath all other UI controls)
                    lensAndZoomWheelLayer(in: geo)
                        .zIndex(0)

                    // Left Monitoring Tools Rail
                    leftToolRail(in: geo)
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
                        .zIndex(1)

                    // Top HUD Status Bar
                    topStatusBar(in: geo)
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
                        .zIndex(2)

                    // A fixed overlay, independent of the bottom deck's layout.
                    drawerLayer(in: geo)
                        .zIndex(3)

                    // Keep the deck stationary and above the drawer during its slide.
                    bottomExposureDeck(in: geo)
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
                        .zIndex(4)

                    // Right Record Grip (Shutter Trigger & Scopes on top)
                    rightRecordGrip(in: geo)
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .trailing)
                        .zIndex(5)

                }

                // Interactive Toast Pill
                if let toast = viewModel.activeToast {
                    let isOffState = toast.contains("OFF") || toast.contains("Disabled")
                    let isLockState = toast.contains("Lock")
                    HStack(spacing: 6) {
                        Image(systemName: isLockState ? "lock.fill" : (isOffState ? "minus.circle.fill" : "checkmark.circle.fill"))
                            .font(.system(size: isLockState ? 10 : 11, weight: .semibold))
                            .foregroundColor(isLockState ? Color.white : (isOffState ? OwLensTheme.textSecondary : OwLensTheme.audioNominal))
                        Text(toast)
                            .font(.appFont(.medium, size: 12))
                            .foregroundColor(.white)
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 7)
                    .glassPanel(cornerRadius: OwLensTheme.radiusCard, border: OwLensTheme.glassBorderActive, background: OwLensTheme.glassBaseHeavy)
                    .padding(.top, max(48, ScreenGeometry.topPadding(in: geo) + (portrait ? 80 : 38)))
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
                    .transition(.move(edge: .top).combined(with: .opacity))
                    .allowsHitTesting(false)
                    .zIndex(30)
                }
            }
            .frame(width: geo.size.width, height: geo.size.height)
            .overlayPreferenceValue(EncodingFieldAnchorKey.self) { anchors in
                encodingDropdownLayer(anchors: anchors)
            }
            .overlayPreferenceValue(LUTFieldAnchorKey.self) { anchors in
                lutDropdownLayer(anchors: anchors)
            }
        }
        .opacity(viewModel.isHUDHidden ? 0 : 1)
        .allowsHitTesting(!viewModel.isHUDHidden)
        .accessibilityHidden(viewModel.isHUDHidden)
        .onChange(of: viewModel.activePanel) { _, panel in
            if panel != .bitrate { encodingDropdown = nil }
            if panel != .lut { lutDropdown = nil }
        }
        .onChange(of: viewModel.isHUDHidden) { _, hidden in
            if hidden { encodingDropdown = nil; lutDropdown = nil }
        }
        .onChange(of: isTopLocked) { _, locked in
            if locked { encodingDropdown = nil; lutDropdown = nil }
        }
        .onChange(of: viewModel.isSwitchingLens || viewModel.isSwitchingMic) { _, switching in
            if switching { encodingDropdown = nil; lutDropdown = nil }
        }
        .simultaneousGesture(
            MagnificationGesture()
                .onChanged { scale in
                    viewModel.handlePinchChanged(scale: scale)
                }
                .onEnded { _ in
                    viewModel.handlePinchEnded()
                },
            including: viewModel.activePanel == nil ? .all : .subviews
        )
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.22), value: viewModel.isHUDHidden)
        // Drawer animation is scoped to drawerLayer, not the entire live HUD.
    }

    // MARK: - Screen Safe Area & Notch Geometry Helper

    private enum ScreenGeometry {
        static var windowInsets: UIEdgeInsets {
            let activeScene = UIApplication.shared.connectedScenes
                .compactMap({ $0 as? UIWindowScene })
                .first(where: { $0.activationState == .foregroundActive }) ?? UIApplication.shared.connectedScenes
                .compactMap({ $0 as? UIWindowScene })
                .first

            var insets = activeScene?.windows.first(where: { $0.isKeyWindow })?.safeAreaInsets
                ?? activeScene?.windows.first?.safeAreaInsets
                ?? .zero

            // If bottom has home indicator (>= 20pt) but left/right report < 30pt (e.g. edge case or early layout pass),
            // determine the notch side from interface orientation so the UI is NEVER under the notch:
            if insets.bottom >= 20 && insets.left < 30 && insets.right < 30 {
            let orientation = activeScene?.effectiveGeometry.interfaceOrientation ?? .landscapeRight
                if orientation == .landscapeLeft {
                    // Home button on left -> Notch is on the RIGHT
                    insets.right = 59
                } else {
                    // Home button on right -> Notch is on the LEFT
                    insets.left = 59
                }
            }

            return insets
        }

        /// Effective safe padding for leading edge (clears notch/Dynamic Island + generous margin)
        static func leadingPadding(in geo: GeometryProxy) -> CGFloat {
            let insets = windowInsets
            if geo.size.height > geo.size.width { return 10 }
            let notch = max(geo.safeAreaInsets.leading, insets.left)
            return notch >= 30 ? (notch + 20) : 28
        }

        /// Effective safe padding for trailing edge (clears notch/Dynamic Island + generous margin)
        static func trailingPadding(in geo: GeometryProxy) -> CGFloat {
            let insets = windowInsets
            if geo.size.height > geo.size.width { return 10 }
            let notch = max(geo.safeAreaInsets.trailing, insets.right)
            return notch >= 30 ? (notch + 20) : 28
        }

        /// Effective safe padding for top edge
        static func topPadding(in geo: GeometryProxy) -> CGFloat {
            let insets = windowInsets
            let safeTop = max(geo.safeAreaInsets.top, insets.top)
            return max(12, safeTop + 4)
        }

        /// Effective safe padding for bottom edge
        static func bottomPadding(in geo: GeometryProxy) -> CGFloat {
            let insets = windowInsets
            let safeBottom = max(geo.safeAreaInsets.bottom, insets.bottom)
            return max(16, safeBottom)
        }
    }

    private func portraitHUD(in geo: GeometryProxy) -> some View {
        let top = ScreenGeometry.topPadding(in: geo)
        let bottom = ScreenGeometry.bottomPadding(in: geo)
        return ZStack {
            VStack(spacing: 8) {
                HStack {
                    leftStatusGroup
                    Spacer(minLength: 2)
                    rightStatusGroup
                }
                centerStatusGroup
                if viewModel.showScopes && viewModel.activePanel == nil {
                    ScopesContainerView(monitor: viewModel.scopeMonitor, mode: "Both")
                        .frame(maxWidth: .infinity, alignment: .trailing)
                        .allowsHitTesting(false)
                }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 12)
            .padding(.top, top)

            if viewModel.activePanel == nil {
                LensAndZoomWheelControl(viewModel: viewModel, zoomMonitor: viewModel.zoomMonitor)
                    .padding(.trailing, 12)
                    .frame(maxWidth: .infinity, alignment: .trailing)
            }

            VStack(spacing: 10) {
                Spacer(minLength: 0)
                if viewModel.activePanel == nil { leftToolRail(in: geo) }
                bottomExposureDeck(in: geo)
                HStack {
                    screenDimmingButton
                    Spacer()
                    recordButton
                    Spacer()
                    rememberSettingsButton
                }
                .padding(.horizontal, 30)
            }
            .padding(.bottom, bottom)
            drawerLayer(in: geo)
        }
    }

    private func aspectLabel(openGate: Bool) -> String {
        if portrait { return openGate ? "3:4" : "9:16" }
        return openGate ? "4:3" : "16:9"
    }

    private func dimensions(_ format: RecordingFormat) -> String {
        portrait ? "\(format.height)×\(format.width)" : format.detailLabel
    }

    // MARK: - Top Status Bar

    private func topStatusBar(in geo: GeometryProxy) -> some View {
        let safeLeading = ScreenGeometry.leadingPadding(in: geo)
        let safeTrailing = ScreenGeometry.trailingPadding(in: geo)
        let safeTop = ScreenGeometry.topPadding(in: geo)

        return ZStack {
            // Layer 1: True Mathematical Center (Pinned directly to geo.size.width / 2)
            centerStatusGroup
                .frame(maxWidth: .infinity, alignment: .center)

            // Layer 2: Leading Telemetry
            leftStatusGroup
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.leading, safeLeading)

            // Layer 3: Trailing Save & Battery
            rightStatusGroup
                .frame(maxWidth: .infinity, alignment: .trailing)
                .padding(.trailing, safeTrailing)
        }
        .owGlassGroup()
        .padding(.top, safeTop)
    }

    private var isTopLocked: Bool {
        viewModel.controlsLocked || viewModel.isRecording || viewModel.isSaving || viewModel.isDeviceUnsupportedForLog
    }

    private struct RecordingStatus: View {
        @ObservedObject var clock: RecordingClock
        let isRecording: Bool

        var body: some View {
            if isRecording {
                // Unified Cinema Recording & Media Telemetry Capsule
                HStack(spacing: 7) {
                    HStack(spacing: 5) {
                        Circle()
                            .fill(OwLensTheme.recordingRed)
                            .frame(width: 7, height: 7)
                        Text("REC")
                            .font(.appFont(.bold, size: 10))
                            .foregroundColor(OwLensTheme.recordingRed)
                        Text(clock.elapsed)
                            .font(.appMono(.bold, size: 12))
                            .foregroundColor(.white)
                    }

                    Rectangle()
                        .fill(Color.white.opacity(0.20))
                        .frame(width: 1, height: 12)

                    HStack(spacing: 4) {
                        Image(systemName: "internaldrive")
                            .font(.system(size: 9, weight: .semibold))
                        Text("REM \(clock.remaining)")
                            .font(.appMono(.semiBold, size: 10))
                    }
                    .foregroundColor(clock.secondsLeft < 60 ? OwLensTheme.recordingRed : (clock.secondsLeft < 180 ? OwLensTheme.amberWarning : OwLensTheme.textSecondary))
                }
                .padding(.horizontal, 9)
                .frame(height: 30)
                .glassPanel(
                    cornerRadius: OwLensTheme.radiusCard,
                    border: OwLensTheme.glassBorderRed,
                    background: OwLensTheme.glassBaseHeavy
                )
                .lineLimit(1)
                .fixedSize(horizontal: true, vertical: false)
            } else {
                // Not recording: Show storage remaining estimate
                HStack(spacing: 4) {
                    Image(systemName: "internaldrive")
                        .font(.system(size: 9, weight: .medium))
                    Text("REM \(clock.remaining)")
                        .font(.appMono(.medium, size: 10))
                }
                .foregroundColor(OwLensTheme.textSecondary)
                .padding(.horizontal, 8)
                .frame(height: 30)
                .glassPanel(cornerRadius: OwLensTheme.radiusCard, border: OwLensTheme.glassBorder, background: OwLensTheme.glassBase)
                .lineLimit(1)
                .fixedSize(horizontal: true, vertical: false)
            }
        }
    }

    private var leftStatusGroup: some View {
        HStack(spacing: 6) {
            RecordingStatus(clock: viewModel.recordingClock, isRecording: viewModel.isRecording)

            if !viewModel.isRecording {
                let locked = orientationLock.lockedOrientation != nil
                Button {
                    Haptics.selection()
                    orientationLock.toggle()
                } label: {
                    Image(systemName: locked ? "lock.rotation" : "rotate.right")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundColor(locked ? .white : OwLensTheme.textSecondary)
                        .frame(width: 34, height: 30)
                        .glassPanel(cornerRadius: OwLensTheme.radiusCard, interactive: true)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(isTopLocked)
                .accessibilityLabel(locked ? "Unlock orientation" : "Lock orientation")
                .accessibilityValue(locked ? "Locked" : "Automatic")
            }

            if viewModel.droppedFrames > 0 {
                HStack(spacing: 4) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.system(size: 9, weight: .semibold))
                    Text("\(viewModel.droppedFrames) DROPS")
                        .font(.appMono(.semiBold, size: 9))
                }
                .foregroundColor(OwLensTheme.amberWarning)
                .padding(.horizontal, 8)
                .frame(height: 30)
                .glassPanel(cornerRadius: OwLensTheme.radiusCard, border: OwLensTheme.amberWarning.opacity(0.4))
                .lineLimit(1)
                .fixedSize(horizontal: true, vertical: false)
            }
        }
    }

    private var batteryIndicator: some View {
        let level = viewModel.batteryLevel
        let isCharging = viewModel.isBatteryCharging
        let percent: Int? = level >= 0 ? Int(max(0, min(100, (level * 100).rounded()))) : nil
        let isLow = level >= 0 && level < 0.20
        let statusColor: Color = isLow ? OwLensTheme.recordingRed : (isCharging ? OwLensTheme.audioNominal : OwLensTheme.textPrimary)

        return HStack(spacing: 4) {
            HStack(spacing: 0) {
                ZStack(alignment: .leading) {
                    RoundedRectangle(cornerRadius: 2.5, style: .continuous)
                        .strokeBorder(statusColor.opacity(0.50), lineWidth: 1)
                        .background(
                            RoundedRectangle(cornerRadius: 2.5, style: .continuous)
                                .fill(Color.black.opacity(0.35))
                        )
                        .frame(width: 20, height: 11)

                    if let pct = percent {
                        RoundedRectangle(cornerRadius: 1.5, style: .continuous)
                            .fill(statusColor)
                            .frame(width: max(2, CGFloat(pct) / 100.0 * 16), height: 7)
                            .padding(.leading, 2)
                    }
                }

                // Terminal nub
                Capsule()
                    .fill(statusColor.opacity(0.50))
                    .frame(width: 1.5, height: 4)
                    .offset(x: 0.5)
            }

            HStack(spacing: 1) {
                if isCharging {
                    Image(systemName: "bolt.fill")
                        .font(.system(size: 7, weight: .bold))
                        .foregroundColor(OwLensTheme.audioNominal)
                }
                Text(percent != nil ? "\(percent!)%" : "--%")
                    .font(.appMono(.bold, size: 9))
                    .foregroundColor(isLow ? OwLensTheme.recordingRed : OwLensTheme.textPrimary)
            }
        }
        .padding(.horizontal, 7)
        .frame(height: 30)
        .glassPanel(cornerRadius: OwLensTheme.radiusCard)
        .lineLimit(1)
        .fixedSize(horizontal: true, vertical: false)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Battery")
        .accessibilityValue("\(percent.map { "\($0) percent" } ?? "unknown charge")\(isCharging ? ", charging" : "")")
    }

    private var centerStatusGroup: some View {
        HStack(spacing: 6) {
            // Resolution and framing
            formatPill

            // Log Profile Selector Button (Single tap cycles, long-press opens drawer)
            logCurvePill

            // Denoise Selector Button (Tap opens drawer)
            denoisePill
        }
    }

    private var formatPill: some View {
        let format = viewModel.selectedFormat
        let locked = isTopLocked || viewModel.isSwitchingLens
        return Button {
            Haptics.selection()
            viewModel.togglePanel(.format)
        } label: {
            HStack(spacing: 4) {
                Text(format == .openGate ? "2K" : format.shortLabel)
                    .font(.appFont(.bold, size: 12))
                    .foregroundColor(OwLensTheme.textPrimary)
                Text(aspectLabel(openGate: format.openAspect))
                    .font(.appMono(.medium, size: 8))
                    .foregroundColor(OwLensTheme.textSecondary)
                Image(systemName: viewModel.activePanel == .format ? "chevron.up" : "chevron.down")
                    .font(.system(size: 8, weight: .semibold))
                    .foregroundColor(OwLensTheme.textSecondary)
            }
            .lineLimit(1)
            .fixedSize()
            .padding(.horizontal, 7)
            .frame(height: 30)
            .glassPanel(cornerRadius: OwLensTheme.radiusCard, interactive: !locked)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(locked)
        .opacity(locked ? 0.4 : 1)
        .accessibilityLabel("Resolution")
        .accessibilityValue(format.shortLabel + ", " + aspectLabel(openGate: format.openAspect) + ", " + dimensions(format))
        .accessibilityHint("Shows available resolutions")
    }

    private var logCurvePill: some View {
        HStack(spacing: 5) {
            Text(viewModel.selectedCurve.shortLabel)
                .font(.appFont(.bold, size: 11))
                .foregroundColor(isTopLocked ? OwLensTheme.textDisabled : OwLensTheme.textPrimary)
                .lineLimit(1)
                .fixedSize(horizontal: true, vertical: false)
            Text("10-BIT")
                .font(.appMono(.bold, size: 8))
                .foregroundColor(isTopLocked ? OwLensTheme.textDisabled : .white)
                .padding(.horizontal, 4)
                .padding(.vertical, 1.5)
                .background(
                    RoundedRectangle(cornerRadius: 3, style: .continuous)
                        .fill(Color.white.opacity(0.18))
                )
                .lineLimit(1)
                .fixedSize()
        }
        .padding(.horizontal, 8)
        .frame(height: 30)
        .glassPanel(cornerRadius: OwLensTheme.radiusCard, interactive: true)
        .contentShape(Rectangle())
        .onTapGesture {
            guard !isTopLocked else { return }
            Haptics.selection()
            viewModel.toggleLogCurve()
        }
        .onLongPressGesture(minimumDuration: 0.45) {
            guard !isTopLocked else { return }
            Haptics.impact(.medium)
            viewModel.togglePanel(.logCurve)
        }
        .disabled(isTopLocked)
        .opacity(isTopLocked ? 0.4 : 1.0)
    }

    private var denoisePill: some View {
        Button {
            guard !isTopLocked else { return }
            Haptics.selection()
            viewModel.togglePanel(.denoise)
        } label: {
            HStack(spacing: 4) {
                Image(systemName: "sparkles")
                    .font(.system(size: 9, weight: .semibold))
                Text(viewModel.denoiseStrength > 0.001 ? "DN \(String(format: "%.1f", viewModel.denoiseStrength))" : "DN OFF")
                    .font(.appMono(.bold, size: 9))
                    .lineLimit(1)
                    .fixedSize()
            }
            .foregroundColor(isTopLocked ? OwLensTheme.textDisabled : (viewModel.denoiseStrength > 0.001 ? OwLensTheme.accent : OwLensTheme.textSecondary))
            .padding(.horizontal, 7)
            .frame(height: 30)
            .glassPanel(cornerRadius: OwLensTheme.radiusCard, interactive: true)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(isTopLocked)
        .opacity(isTopLocked ? 0.4 : 1.0)
    }

    private var rightStatusGroup: some View {
        HStack(spacing: 6) {
            batteryIndicator
            // Save Destination (Photos vs Files - tap cycles, long-press opens drawer)
            HStack {
                Image(systemName: saveDestinationIcon(viewModel.selectedSaveDestination))
                    .font(.system(size: 11, weight: .medium))
                    .foregroundColor(isTopLocked ? OwLensTheme.textDisabled : OwLensTheme.textSecondary)
            }
            .frame(width: 34, height: 30)
            .glassPanel(cornerRadius: OwLensTheme.radiusCard, interactive: true)
            .contentShape(Rectangle())
            .onTapGesture {
                guard !isTopLocked else { return }
                Haptics.selection()
                toggleSaveDestination()
            }
            .onLongPressGesture(minimumDuration: 0.45) {
                guard !isTopLocked else { return }
                Haptics.impact(.medium)
                viewModel.togglePanel(.save)
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("Save destination")
            .accessibilityValue(viewModel.selectedSaveDestination.label)
            .accessibilityAddTraits(.isButton)
            .accessibilityAction { if !isTopLocked { toggleSaveDestination() } }
            .accessibilityAction(named: "Open save settings") { if !isTopLocked { viewModel.togglePanel(.save) } }
            .disabled(isTopLocked)
            .opacity(isTopLocked ? 0.4 : 1.0)
        }
    }

    // MARK: - Left Monitoring Tools Rail

    private func leftToolRail(in geo: GeometryProxy) -> some View {
        let safeLeading = ScreenGeometry.leadingPadding(in: geo)

        let layout = portrait ? AnyLayout(HStackLayout(spacing: 4)) : AnyLayout(VStackLayout(spacing: 4))
        return layout {
            lutToolButton

            monitoringToolButton("Framing grid",
                systemName: "grid",
                isActive: viewModel.showGrid
            ) {
                viewModel.toggleGrid()
            }

            monitoringToolButton("Horizon level",
                systemName: "level",
                isActive: viewModel.showLevel
            ) {
                viewModel.toggleLevel()
            }

            monitoringToolButton("Highlight zebras",
                zebra: true,
                isActive: viewModel.showClipping
            ) {
                viewModel.toggleClipping()
            }

            monitoringToolButton("Focus peaking",
                systemName: "viewfinder",
                isActive: viewModel.showFocusPeaking
            ) {
                viewModel.toggleFocusPeaking()
            }

            monitoringToolButton("Histogram and waveform",
                systemName: "chart.xyaxis.line",
                isActive: viewModel.showScopes
            ) {
                viewModel.toggleScopes()
            }

        }
        .padding(4)
        .owGlassGroup()
        .padding(.leading, portrait ? 0 : safeLeading)
    }

    private var lutToolButton: some View {
        let isActive = viewModel.showDisplayLUT
        let labelText = viewModel.isCustomLUTActive ? "LUT" : "709"
        return Button {
            Haptics.selection()
            viewModel.togglePanel(.lut)
        } label: {
            Text(labelText)
                .font(.system(size: 11, weight: .bold, design: .monospaced))
                .foregroundColor(isActive ? OwLensTheme.selectedInk : OwLensTheme.textSecondary)
                .frame(width: 38, height: 38)
                .glassSelection(selected: isActive, radius: OwLensTheme.radiusCard)
                .frame(width: 44, height: 42)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .simultaneousGesture(
            LongPressGesture(minimumDuration: 0.45).onEnded { _ in
                Haptics.selection()
                viewModel.toggleDisplayLUT()
            }
        )
        .accessibilityLabel("Preview LUT")
        .accessibilityValue(viewModel.isCustomLUTActive ? (viewModel.selectedLUT?.name ?? "Custom LUT") : (isActive ? "Rec. 709" : "Log"))
        .accessibilityHint("Tap to choose a preview LUT or long press to toggle on and off")
        .accessibilityAction(named: isActive ? "Disable preview LUT" : "Enable preview LUT") {
            viewModel.toggleDisplayLUT()
        }
    }

    private func monitoringToolButton(
        _ title: String,
        systemName: String? = nil,
        text: String? = nil,
        zebra: Bool = false,
        isActive: Bool,
        action: @escaping () -> Void
    ) -> some View {
        Button {
            Haptics.selection()
            action()
        } label: {
            Group {
                if zebra {
                    ZebraStripeIcon(isActive: isActive)
                        .frame(width: 17, height: 14)
                } else if let text {
                    Text(text)
                        .font(.system(size: 11, weight: .bold, design: .monospaced))
                } else if let systemName {
                    Image(systemName: systemName)
                        .font(.system(size: 14, weight: .medium))
                }
            }
            .foregroundColor(isActive ? OwLensTheme.selectedInk : OwLensTheme.textSecondary)
            .frame(width: 38, height: 38)
            .glassSelection(selected: isActive, radius: OwLensTheme.radiusCard)
            .frame(width: 44, height: 42)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(title)
        .accessibilityValue(isActive ? "On" : "Off")
    }

    // MARK: - Bottom Exposure Deck

    private func bottomExposureDeck(in geo: GeometryProxy) -> some View {
        let safeBottom = ScreenGeometry.bottomPadding(in: geo)

        let scale = portrait ? min(1, (geo.size.width - 32) / 374) : 1
        return HStack(spacing: portrait ? 4 : 6) {
            // ISO & Shutter Angle
            deckTile(
                title: "EXPOSURE",
                value: exposureSummaryValue,
                subvalue: viewModel.shutterSpeedText.isEmpty ? "MANUAL" : viewModel.shutterSpeedText,
                isSelected: viewModel.activePanel == .exposure,
                isDisabled: exposureControlsDisabled,
                width: 98 * scale
            ) {
                viewModel.togglePanel(.exposure)
            }

            // White Balance Kelvin
            deckTile(
                title: "WB",
                value: "\(Int(viewModel.wbKelvin))K",
                subvalue: viewModel.isAutoWhiteBalanceEnabled ? "AUTO" : "MANUAL",
                isSelected: viewModel.activePanel == .wb,
                isDisabled: exposureControlsDisabled,
                width: 72 * scale
            ) {
                viewModel.togglePanel(.wb)
            }

            deckTile(
                title: "FOCUS",
                value: viewModel.supportsManualFocus ? "MF" : "FIXED",
                subvalue: viewModel.supportsManualFocus ? String(format: "%.2f", viewModel.focusLensPosition) : "LENS",
                isSelected: viewModel.activePanel == .focus,
                isDisabled: !viewModel.supportsManualFocus || (exposureControlsDisabled && !viewModel.canPullFocus),
                width: 64 * scale
            ) {
                viewModel.togglePanel(.focus)
            }

            // Codec & Bitrate
            deckTile(
                title: viewModel.selectedCodec == .hevc ? "BITRATE" : "CODEC",
                value: viewModel.selectedCodec == .hevc ? "\(viewModel.selectedBitrate.label)M" : (viewModel.selectedCodec == .proRes422HQ ? "HQ" : "422"),
                subvalue: viewModel.selectedCodec == .hevc ? "HEVC" : "PRORES",
                isSelected: viewModel.activePanel == .bitrate,
                isDisabled: viewModel.isRecording || viewModel.isSaving || viewModel.controlsLocked,
                width: 68 * scale
            ) {
                viewModel.togglePanel(.bitrate)
            }

            // Audio Source with Live VU Meter
            audioDeckTile(width: 72 * scale)
        }
        .owGlassGroup()
        .padding(.horizontal, portrait ? 8 : 40)
        .padding(.bottom, portrait ? 0 : safeBottom)
    }

    private func audioDeckTile(width: CGFloat) -> some View {
        AudioDeckTile(width: width,
            audioMonitor: viewModel.audioMonitor,
            isSelected: viewModel.activePanel == .mic,
            isDisabled: viewModel.isRecording || viewModel.isSaving || viewModel.controlsLocked,
            isMuted: viewModel.audioInputPreference.muted,
            isUnavailable: viewModel.isMicUnavailable,
            micShortName: micShortName,
            showStereo: true,
            showClip: true
        ) {
            Haptics.selection()
            viewModel.togglePanel(.mic)
        }
    }

    private func deckTile(
        title: String,
        value: String,
        subvalue: String,
        isSelected: Bool,
        isDisabled: Bool,
        width: CGFloat,
        action: @escaping () -> Void
    ) -> some View {
        Button {
            Haptics.selection()
            action()
        } label: {
            VStack(spacing: 2) {
                Text(title)
                    .font(.appMono(.medium, size: 7))
                    .foregroundColor(isSelected ? OwLensTheme.selectedInk.opacity(0.50) : OwLensTheme.textMuted)
                Text(value)
                    .font(.appMono(.semiBold, size: 12))
                    .foregroundColor(isSelected ? OwLensTheme.selectedInk : (isDisabled ? OwLensTheme.textDisabled : OwLensTheme.textPrimary))
                    .lineLimit(1)
                    .minimumScaleFactor(0.75)
                Text(subvalue)
                    .font(.appMono(.regular, size: 7))
                    .foregroundColor(isSelected ? OwLensTheme.selectedInk.opacity(0.40) : OwLensTheme.textMuted)
                    .lineLimit(1)
            }
            .frame(width: width, height: 44)
            .glassDeckTile(selected: isSelected, disabled: isDisabled)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(isDisabled)
    }

    private var exposureSummaryValue: String {
        "\(Int(viewModel.isoValue))/\(Int(viewModel.shutterValue))°"
    }

    private var exposureControlsDisabled: Bool {
        viewModel.controlsLocked || viewModel.isRecording || viewModel.isSaving || viewModel.isDeviceUnsupportedForLog
    }

    // MARK: - Transient Status & Floating Panels

    private func drawerLayer(in geo: GeometryProxy) -> some View {
        let clearance = ScreenGeometry.bottomPadding(in: geo) + 44 + 8 + (portrait ? 78 : 0)

        return ZStack(alignment: .bottom) {
            // The host remains the same size when the drawer is inserted or removed.
            Color.clear.allowsHitTesting(false)
            VStack(spacing: 6) {
                if let err = viewModel.errorMessage {
                    Button {
                        viewModel.errorMessage = nil
                    } label: {
                        messageBadge(icon: "xmark.octagon.fill", text: err, color: OwLensTheme.recordingRed)
                    }
                    .buttonStyle(.plain)
                }

                if viewModel.thermalState != .nominal {
                    messageBadge(icon: "thermometer.medium", text: thermalMessage, color: thermalColor)
                }

                ZStack(alignment: .bottom) {
                    if let panel = viewModel.activePanel, !viewModel.isSaving,
                       !viewModel.isRecording || (panel == .focus && viewModel.canPullFocus) || (panel == .lut && !viewModel.controlsLocked) {
                        floatingAdjustmentPanel(panel)
                            .id(panel)
                            .transition(windowTransition)
                            .zIndex(1)
                    }
                }
                .animation(windowMotion(isPresented: viewModel.activePanel != nil), value: viewModel.activePanel)
            }
            .padding(.horizontal, portrait ? 8 : 80)
            .padding(.bottom, clearance)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func messageBadge(icon: String, text: String, color: Color) -> some View {
        HStack(spacing: 6) {
            Image(systemName: icon)
                .font(.system(size: 10, weight: .medium))
            Text(text)
                .font(.appFont(.medium, size: 11))
                .lineLimit(1)
        }
        .foregroundColor(color)
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .glassPanel(cornerRadius: OwLensTheme.radiusCard, border: color.opacity(0.25), background: OwLensTheme.glassBaseHeavy)
    }

    // MARK: - Floating Adjustment Drawer Panels

    @ViewBuilder
    private func floatingAdjustmentPanel(_ panel: CameraViewModel.ControlPanel) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            switch panel {
            case .exposure, .iso, .shutter:
                exposureDrawerContent

            case .wb:
                whiteBalanceDrawerContent

            case .focus:
                focusDrawerContent

            case .format:
                formatDrawerContent

            case .bitrate:
                bitrateDrawerContent

            case .mic:
                micDrawerContent

            case .save:
                saveDrawerContent

            case .lens:
                lensDrawerContent

            case .logCurve:
                logCurveDrawerContent

            case .denoise:
                denoiseDrawerContent

            case .lut:
                lutDrawerContent
            }
        }
        .padding(.horizontal, 12)
        .padding(.top, 4)
        .padding(.bottom, 10)
        .frame(maxWidth: panel == .focus ? 360 : (panel == .mic || panel == .bitrate || panel == .lut ? 400 : 560))
        .glassPanel(cornerRadius: OwLensTheme.radiusLg, border: OwLensTheme.glassBorderActive, background: Color.black.opacity(0.32))
        .shadow(color: Color.black.opacity(0.35), radius: 14, x: 0, y: 5)
    }

    // MARK: - Drawer Sub-views

    private var logCurveDrawerContent: some View {
        VStack(alignment: .leading, spacing: 10) {
            drawerHeader(title: "LOG COLOR PROFILE")

            VStack(spacing: 8) {
                ForEach(LogCurveType.uiCases, id: \.self) { curve in
                    let isSelected = viewModel.selectedCurve == curve
                    Button {
                        Haptics.selection()
                        viewModel.selectedCurve = curve
                        viewModel.showToast("\(curve.displayName) · 10-Bit")
                    } label: {
                        HStack {
                            VStack(alignment: .leading, spacing: 3) {
                                HStack(spacing: 6) {
                                    Text(curve.displayName)
                                        .font(.appFont(isSelected ? .semiBold : .medium, size: 12))
                                        .foregroundColor(isSelected ? OwLensTheme.selectedInk : OwLensTheme.textPrimary)
                                    Text("10-BIT")
                                        .font(.appMono(.bold, size: 8))
                                        .foregroundColor(isSelected ? OwLensTheme.selectedInk.opacity(0.75) : .white)
                                        .padding(.horizontal, 4)
                                        .padding(.vertical, 1.5)
                                        .background(
                                            RoundedRectangle(cornerRadius: 3, style: .continuous)
                                                .fill(isSelected ? Color.black.opacity(0.12) : Color.white.opacity(0.18))
                                        )
                                }
                                Text(curve.profileDetail)
                                    .font(.appFont(.regular, size: 9))
                                    .foregroundColor(isSelected ? OwLensTheme.selectedInk.opacity(0.60) : OwLensTheme.textSecondary)
                            }
                            Spacer()
                            if isSelected {
                                Image(systemName: "checkmark.circle.fill")
                                    .foregroundColor(OwLensTheme.selectedInk)
                                    .font(.system(size: 14, weight: .semibold))
                            }
                        }
                        .padding(.horizontal, 12)
                        .padding(.vertical, 10)
                        .glassSelection(selected: isSelected, radius: OwLensTheme.radiusCard)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
            }
        }
    }

    private var denoiseDrawerContent: some View {
        VStack(alignment: .leading, spacing: 12) {
            drawerHeader(title: "NOISE REDUCTION")

            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Text("DENOISE STRENGTH")
                        .font(.appMono(.medium, size: 8))
                        .foregroundColor(OwLensTheme.textMuted)
                    Spacer()
                    Text(viewModel.denoiseStrength <= 0.001 ? "OFF" : String(format: "%.2f", viewModel.denoiseStrength))
                        .font(.appMono(.bold, size: 10))
                        .foregroundColor(viewModel.denoiseStrength > 0.001 ? OwLensTheme.accent : OwLensTheme.textMuted)
                }

                HStack(spacing: 10) {
                    Text("0.0")
                        .font(.appMono(.regular, size: 9))
                        .foregroundColor(OwLensTheme.textMuted)

                    Slider(value: $viewModel.denoiseStrength, in: 0.0...1.0, step: 0.05)
                        .tint(OwLensTheme.accent)

                    Text("1.0")
                        .font(.appMono(.regular, size: 9))
                        .foregroundColor(OwLensTheme.textMuted)
                }
            }
        }
    }

    private var exposureDrawerContent: some View {
        VStack(alignment: .leading, spacing: 10) {
            drawerHeader(title: "EXPOSURE")

            VStack(spacing: 8) {
                // ISO Stepped Stop Control
                HStack(spacing: 10) {
                    Text("ISO")
                        .font(.appMono(.semiBold, size: 10))
                        .foregroundColor(OwLensTheme.textSecondary)
                        .frame(width: 36, alignment: .leading)

                    stopStepper(
                        index: $viewModel.isoStopIndex,
                        count: viewModel.isoStops.count,
                        label: String(format: "%.0f", viewModel.isoValue),
                        onNudge: { viewModel.nudgeISO($0) }
                    )
                }

                // Shutter Angle Stepper Control & Cinema Snap Targets
                HStack(spacing: 10) {
                    Text("ANG")
                        .font(.appMono(.semiBold, size: 10))
                        .foregroundColor(OwLensTheme.textSecondary)
                        .frame(width: 36, alignment: .leading)

                    shutterStepper
                }

                // Quick Cinema Angle Presets
                HStack(spacing: 4) {
                    ForEach([180.0, 172.8, 90.0, 45.0], id: \.self) { angle in
                        let isMatch = abs(viewModel.shutterValue - Float(angle)) < 1.0
                        Button {
                            Haptics.selection()
                            viewModel.setShutterAngleWithSnapping(Float(angle))
                        } label: {
                            Text(angle == 180.0 ? "180°" : String(format: "%.1f°", angle))
                                .font(.appMono(isMatch ? .semiBold : .regular, size: 9))
                                .foregroundColor(isMatch ? OwLensTheme.selectedInk : OwLensTheme.textSecondary)
                                .padding(.horizontal, 7)
                                .padding(.vertical, 4)
                                .glassSelection(selected: isMatch, radius: 6)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
        }
    }

    private var whiteBalanceDrawerContent: some View {
        VStack(alignment: .leading, spacing: 10) {
            drawerHeaderRow(
                title: "WHITE BALANCE",
                isAutoOn: Binding(get: { viewModel.isAutoWhiteBalanceEnabled }, set: { viewModel.setAutoWBFromPanel($0) }),
                autoLabel: "AUTO"
            )

            if viewModel.isAutoWhiteBalanceEnabled {
                HStack(spacing: 6) {
                    Circle()
                        .fill(viewModel.isAutoWhiteBalanceAdjusting ? OwLensTheme.amberWarning : OwLensTheme.audioNominal)
                        .frame(width: 5, height: 5)
                    Text("LIVE AWB: \(Int(viewModel.wbKelvin))K · Tint \(Int(viewModel.wbTint))\(viewModel.isAutoWhiteBalanceAdjusting ? " (Adjusting)" : "")")
                        .font(.appMono(.medium, size: 10))
                        .foregroundColor(OwLensTheme.textSecondary)
                }
                .padding(.top, 2)
            } else {
                VStack(spacing: 8) {
                    // Kelvin Stop Stepper
                    stopStepper(
                        index: $viewModel.wbStopIndex,
                        count: viewModel.wbStops.count,
                        label: String(format: "%.0fK", viewModel.wbKelvin),
                        onNudge: { viewModel.nudgeWB($0) }
                    )

                    // Quick Presets with Icons
                    HStack(spacing: 4) {
                        ForEach([
                            ("Tungsten", "lightbulb.fill", Float(3200)),
                            ("Fluorescent", "sun.haze.fill", Float(4000)),
                            ("Daylight", "sun.max.fill", Float(5600)),
                            ("Shade", "cloud.sun.fill", Float(7000))
                        ], id: \.0) { item in
                            let isMatch = abs(viewModel.wbKelvin - item.2) < 150
                            Button {
                                Haptics.selection()
                                viewModel.wbStopIndex = ExposureStops.nearestIndex(in: viewModel.wbStops, to: item.2)
                            } label: {
                                HStack(spacing: 3) {
                                    Image(systemName: item.1)
                                        .font(.system(size: 8))
                                    Text("\(Int(item.2))K")
                                        .font(.appFont(isMatch ? .semiBold : .regular, size: 9))
                                }
                                .foregroundColor(isMatch ? OwLensTheme.selectedInk : OwLensTheme.textSecondary)
                                .padding(.horizontal, 7)
                                .padding(.vertical, 4)
                                .glassSelection(selected: isMatch, radius: 6)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                        }
                    }

                    // Tint Stepper Control (Green <-> Magenta)
                    HStack(spacing: 10) {
                        Text("TINT")
                            .font(.appMono(.semiBold, size: 10))
                            .foregroundColor(OwLensTheme.textSecondary)
                            .frame(width: 36, alignment: .leading)

                        tintStepper
                    }
                }
            }
        }
    }

    private var focusDrawerContent: some View {
        let busy = viewModel.pullingTo != nil
        let ready = viewModel.canAdjustFocus
        return VStack(spacing: 0) {
            HStack(spacing: 6) {
                ForEach(CameraViewModel.FocusMark.allCases, id: \.self) { mark in
                    let position = viewModel.focusMarks[mark].map { String(format: "%.2f", $0) } ?? "—"
                    focusButton("Set " + mark.rawValue + "  " + position, enabled: ready && !busy) {
                        viewModel.saveFocusMark(mark)
                    }
                }
                drawerCloseButton
            }
            focusStepper
                .frame(height: 44)
                .disabled(!ready)

            HStack(spacing: 8) {
                Text(String(format: "%.1fs", viewModel.pullSeconds))
                    .font(.appMono(.semiBold, size: 12))
                    .monospacedDigit()
                    .frame(width: 44)
                Slider(value: $viewModel.pullSeconds, in: 0.5...10, step: 0.1)
                    .tint(OwLensTheme.textPrimary)
                    .accessibilityLabel("Focus pull duration")
                    .accessibilityValue(String(format: "%.1f seconds", viewModel.pullSeconds))
                Menu {
                    Picker("Focus curve", selection: $viewModel.pullCurve) {
                        ForEach(FocusCurve.allCases, id: \.self) { curve in
                            Text(curve.rawValue).tag(curve)
                        }
                    }
                } label: {
                    HStack(spacing: 5) {
                        Text(viewModel.pullCurve.rawValue)
                        Image(systemName: "chevron.down").font(.system(size: 9))
                    }
                    .font(.appFont(.bold, size: 11))
                    .foregroundColor(OwLensTheme.textPrimary)
                    .frame(width: 100, height: 30)
                    .glassPanel(cornerRadius: OwLensTheme.radiusCard, interactive: true)
                    .frame(height: 44)
                }
                .accessibilityLabel("Focus curve")
                .accessibilityValue(viewModel.pullCurve.rawValue)
            }
            .disabled(busy || !ready)

            HStack(spacing: 6) {
                pullButton(.a)
                focusButton("Stop", enabled: busy) { viewModel.stopFocusPull() }
                pullButton(.b)
            }
        }
    }

    private func pullButton(_ mark: CameraViewModel.FocusMark) -> some View {
        let active = viewModel.pullingTo == mark
        let available = viewModel.focusMarks[mark].map { $0 != viewModel.focusLensPosition } ?? false
        return focusButton((active ? "Pulling " : "To ") + mark.rawValue,
                           enabled: viewModel.canAdjustFocus && available && !active, active: active) {
            viewModel.pullFocus(to: mark)
        }
    }

    private func focusButton(_ title: String, enabled: Bool, active: Bool = false,
                             action: @escaping () -> Void) -> some View {
        Button {
            Haptics.selection()
            action()
        } label: {
            Text(title)
                .font(.appFont(.bold, size: 12))
                .monospacedDigit()
                .lineLimit(1)
                .foregroundColor(active ? OwLensTheme.audioNominal :
                                    (enabled ? OwLensTheme.textPrimary : OwLensTheme.textDisabled))
                .frame(maxWidth: .infinity, minHeight: 30)
                .glassPanel(cornerRadius: OwLensTheme.radiusCard, interactive: enabled)
                .frame(height: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!enabled)
    }

    private var formatDrawerContent: some View {
        VStack(alignment: .leading, spacing: 6) {
            drawerHeader(title: "RESOLUTION")
            if viewModel.availableFormats.isEmpty {
                Text("No supported resolutions for this lens")
                    .font(.appFont(.medium, size: 12))
                    .foregroundColor(OwLensTheme.textSecondary)
            } else {
                resolutionRow(openGate: true)
                resolutionRow(openGate: false)
            }
        }
        .disabled(viewModel.isSwitchingLens || isTopLocked)
    }

    @ViewBuilder
    private func resolutionRow(openGate: Bool) -> some View {
        let formats = viewModel.availableFormats.filter { $0.openAspect == openGate }
            .sorted { $0.width < $1.width }
        if !formats.isEmpty {
            HStack(spacing: 6) {
                VStack(alignment: .leading, spacing: 3) {
                    Text(aspectLabel(openGate: openGate))
                        .font(.appMono(.bold, size: 12))
                        .foregroundColor(OwLensTheme.textPrimary)
                    Text(openGate ? "Open Gate" : (portrait ? "Vertical" : "Widescreen"))
                        .font(.appFont(.medium, size: 10))
                        .foregroundColor(OwLensTheme.textSecondary)
                }
                .frame(width: 72, alignment: .leading)
                ForEach(formats) { format in
                    resolutionChoice(format)
                }
            }
        }
    }

    private func resolutionChoice(_ format: RecordingFormat) -> some View {
        let selected = format == viewModel.selectedFormat
        let title: String
        switch format {
        case .openGate: title = "2K"
        case .hd169: title = "1080p"
        case .gate27: title = "2.7K"
        case .uhd: title = "4K UHD"
        case .gate4K: title = "4K"
        }
        return Button {
            Haptics.selection()
            viewModel.selectResolution(format)
        } label: {
            VStack(spacing: 3) {
                HStack(spacing: 4) {
                    if selected {
                        Image(systemName: "checkmark")
                            .font(.system(size: 10, weight: .bold))
                    }
                    Text(title).font(.appFont(.bold, size: 12))
                }
                Text(dimensions(format))
                    .font(.appMono(.medium, size: 10))
                    .foregroundColor(selected ? OwLensTheme.selectedInk.opacity(0.75) : OwLensTheme.textSecondary)
            }
            .foregroundColor(selected ? OwLensTheme.selectedInk : OwLensTheme.textPrimary)
            .lineLimit(1)
            .minimumScaleFactor(0.8)
            .frame(maxWidth: .infinity, minHeight: 46)
            .glassSelection(selected: selected, radius: OwLensTheme.radiusCard)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(title + ", " + aspectLabel(openGate: format.openAspect))
        .accessibilityValue(dimensions(format))
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private var lutDrawerContent: some View {
        let locked = viewModel.isRecording || viewModel.isSaving
        let selectedCustom = viewModel.selectedLUT
        let currentTitle: String = {
            if !viewModel.showDisplayLUT { return "Log (Flat)" }
            if let custom = selectedCustom { return custom.name }
            return "Rec. 709"
        }()

        return VStack(alignment: .leading, spacing: 8) {
            drawerHeader(title: "PREVIEW LUT")

            HStack(spacing: 8) {
                LUTMenuControl(
                    title: "ACTIVE",
                    value: currentTitle,
                    field: .picker,
                    expanded: lutDropdown == .picker,
                    enabled: true
                ) { toggleLUTDropdown(.picker) }

                LUTMenuControl(
                    title: "OPTIONS",
                    value: locked ? "Locked" : (viewModel.lutImportStatus ?? "Manage"),
                    field: .options,
                    expanded: lutDropdown == .options,
                    enabled: !locked && viewModel.lutImportStatus == nil
                ) { toggleLUTDropdown(.options) }
                .frame(width: 124)
            }

            if let custom = selectedCustom, viewModel.showDisplayLUT {
                HStack(spacing: 8) {
                    Text("INPUT")
                        .font(.appMono(.semiBold, size: 9))
                        .foregroundColor(OwLensTheme.textMuted)
                        .tracking(1.2)
                    ForEach(LUTInputSpace.allCases) { space in
                        let active = custom.inputSpace == space
                        Button {
                            Haptics.selection()
                            viewModel.setLUTInputSpace(space, for: custom)
                        } label: {
                            Text(space.displayName)
                                .font(.appMono(.bold, size: 10))
                                .foregroundColor(active ? OwLensTheme.selectedInk : OwLensTheme.textSecondary)
                                .padding(.horizontal, 10)
                                .padding(.vertical, 5)
                                .glassSelection(selected: active, radius: 6)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                    Spacer(minLength: 4)
                    Text(String(format: "%.0f%%", viewModel.lutIntensity * 100))
                        .font(.appMono(.bold, size: 10))
                        .foregroundColor(OwLensTheme.textPrimary)
                        .frame(width: 34, alignment: .trailing)
                }
                Slider(value: $viewModel.lutIntensity, in: 0...1)
                    .tint(.white)
                    .accessibilityLabel("LUT strength")
            }
        }
    }

    private func toggleLUTDropdown(_ field: LUTDropdownField) {
        Haptics.selection()
        lutDropdown = lutDropdown == field ? nil : field
    }

    private func lutDropdownLayer(anchors: [LUTDropdownField: Anchor<CGRect>]) -> some View {
        let locked = viewModel.isRecording || viewModel.isSaving
        return GeometryReader { geo in
            ZStack {
                Color.clear.allowsHitTesting(false)
                if let field = lutDropdown,
                   viewModel.activePanel == .lut,
                   field != .options || !locked,
                   let anchor = anchors[field] {
                    let rect = geo[anchor]
                    let optionCount: Int = {
                        if field == .picker {
                            return 2 + viewModel.importedLUTs.count
                        } else {
                            var c = 2 // Import File, Import Folder
                            if viewModel.selectedLUT != nil && !locked { c += 1 }
                            if !viewModel.importedLUTs.isEmpty && !locked { c += 1 }
                            return c
                        }
                    }()
                    let rowHeight: CGFloat = 44
                    let maxHeight: CGFloat = min(264, max(132, rect.minY - ScreenGeometry.topPadding(in: geo) - 12))
                    let rawHeight = CGFloat(optionCount) * rowHeight + 8
                    let height = min(rawHeight, maxHeight)
                    let width = field == .picker ? max(220, rect.width) : max(188, rect.width)
                    let minY = ScreenGeometry.topPadding(in: geo) + height / 2
                    let maxY = max(minY, geo.size.height - ScreenGeometry.bottomPadding(in: geo) - height / 2)
                    let y = min(maxY, max(minY, rect.minY - height / 2 - 6))
                    let minX = ScreenGeometry.leadingPadding(in: geo) + width / 2
                    let maxX = max(minX, geo.size.width - ScreenGeometry.trailingPadding(in: geo) - width / 2)
                    let x = min(maxX, max(minX, field == .picker ? rect.minX + width / 2 : rect.maxX - width / 2))

                    Color.clear
                        .contentShape(Rectangle())
                        .onTapGesture { lutDropdown = nil }
                        .accessibilityHidden(true)

                    lutDropdownContent(field, scrollable: rawHeight > maxHeight, locked: locked)
                        .frame(width: width, height: height)
                        .offset(x: x - geo.size.width / 2,
                                y: y - geo.size.height / 2)
                        .id(field)
                        .transition(windowTransition)
                        .zIndex(1)
                }
            }
            .frame(width: geo.size.width, height: geo.size.height)
            .animation(windowMotion(isPresented: lutDropdown != nil), value: lutDropdown)
            .allowsHitTesting(lutDropdown != nil && viewModel.activePanel == .lut)
        }
    }

    @ViewBuilder
    private func lutDropdownContent(_ field: LUTDropdownField, scrollable: Bool, locked: Bool) -> some View {
        let rows = Group {
            if field == .picker {
                lutPickerRow(title: "Log (Flat)", subtitle: "Off", selected: !viewModel.showDisplayLUT) {
                    lutDropdown = nil
                    viewModel.selectLogPreview()
                }
                lutPickerRow(title: "Rec. 709", subtitle: "CST", selected: viewModel.showDisplayLUT && viewModel.selectedLUT == nil) {
                    lutDropdown = nil
                    viewModel.selectRec709Preview()
                }
                ForEach(viewModel.importedLUTs) { item in
                    let isSelected = viewModel.showDisplayLUT && viewModel.selectedLUT?.id == item.id
                    lutPickerRow(title: item.name, subtitle: "\(item.size)³ · \(item.inputSpace.displayName)", selected: isSelected) {
                        lutDropdown = nil
                        viewModel.selectLUT(item)
                    }
                }
            } else {
                lutActionRow(title: "Import .cube Files", icon: "doc.badge.plus", destructive: false) {
                    lutDropdown = nil
                    viewModel.presentLUTPicker()
                }
                lutActionRow(title: "Import LUT Folder", icon: "folder.badge.plus", destructive: false) {
                    lutDropdown = nil
                    viewModel.presentLUTFolderPicker()
                }
                if let current = viewModel.selectedLUT, !locked {
                    lutActionRow(title: "Remove \"\(current.name)\"", icon: "trash", destructive: true) {
                        lutDropdown = nil
                        viewModel.deleteLUT(current)
                    }
                }
                if !viewModel.importedLUTs.isEmpty && !locked {
                    lutActionRow(title: "Remove All LUTs", icon: "trash.slash", destructive: true) {
                        lutDropdown = nil
                        viewModel.clearAllLUTs()
                    }
                }
            }
        }

        Group {
            if scrollable {
                ScrollView(.vertical, showsIndicators: true) {
                    VStack(spacing: 0) { rows }
                }
            } else {
                VStack(spacing: 0) { rows }
            }
        }
        .padding(4)
        .glassPanel(cornerRadius: OwLensTheme.radiusXl, border: OwLensTheme.glassBorderActive,
                    background: OwLensTheme.glassBaseHeavy)
        .contentShape(RoundedRectangle(cornerRadius: OwLensTheme.radiusXl))
        .shadow(color: .black.opacity(0.35), radius: 12, y: 5)
        .accessibilityAction(.escape) { lutDropdown = nil }
    }

    private func lutPickerRow(title: String, subtitle: String, selected: Bool, action: @escaping () -> Void) -> some View {
        Button {
            Haptics.selection()
            action()
        } label: {
            HStack(spacing: 8) {
                Text(title)
                    .font(.appFont(.medium, size: 13))
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
                Spacer(minLength: 4)
                Text(subtitle)
                    .font(.appMono(.medium, size: 9))
                    .foregroundColor(OwLensTheme.textSecondary)
                Image(systemName: "checkmark")
                    .font(.system(size: 11, weight: .semibold))
                    .opacity(selected ? 1 : 0)
                    .accessibilityHidden(true)
            }
            .foregroundColor(OwLensTheme.textPrimary)
            .padding(.horizontal, 10)
            .frame(height: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(EncodingOptionButtonStyle())
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private func lutActionRow(title: String, icon: String, destructive: Bool, action: @escaping () -> Void) -> some View {
        Button {
            Haptics.selection()
            action()
        } label: {
            HStack(spacing: 8) {
                Image(systemName: icon)
                    .font(.system(size: 12, weight: .medium))
                    .frame(width: 16)
                Text(title)
                    .font(.appFont(.medium, size: 13))
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
                Spacer(minLength: 0)
            }
            .foregroundColor(destructive ? OwLensTheme.recordingRed : OwLensTheme.textPrimary)
            .padding(.horizontal, 10)
            .frame(height: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(EncodingOptionButtonStyle())
    }

    private var availableBitrates: [BitratePreset] {
        BitratePreset.allCases.filter { $0.rawValue <= viewModel.selectedFormat.maxBitratePreset.rawValue }
    }

    private var bitrateDrawerContent: some View {
        let isHEVC = viewModel.selectedCodec == .hevc
        return VStack(alignment: .leading, spacing: 8) {
            drawerHeader(title: "ENCODING")

            HStack(spacing: 8) {
                EncodingMenuControl(
                    title: "CODEC", value: viewModel.selectedCodec.displayName,
                    field: .codec, expanded: encodingDropdown == .codec, enabled: true
                ) { toggleEncodingDropdown(.codec) }
                EncodingMenuControl(
                    title: "BITRATE",
                    value: isHEVC ? viewModel.selectedBitrate.displayName : "Fixed quality",
                    field: .bitrate, expanded: encodingDropdown == .bitrate, enabled: isHEVC
                ) { toggleEncodingDropdown(.bitrate) }
                if #available(iOS 17.4, *), isHEVC, viewModel.selectedCurve != .linear {
                    EncodingMenuControl(
                        title: "CHROMA", value: viewModel.preferHEVC422 ? "4:2:2" : "4:2:0",
                        field: nil, expanded: false, enabled: true
                    ) {
                        encodingDropdown = nil
                        Haptics.selection()
                        viewModel.preferHEVC422.toggle()
                    }
                }
            }
            .disabled(isTopLocked || viewModel.isSwitchingLens || viewModel.isSwitchingMic)
        }
    }

    private func toggleEncodingDropdown(_ field: EncodingField) {
        guard !isTopLocked, !viewModel.isSwitchingLens, !viewModel.isSwitchingMic else { return }
        Haptics.selection()
        encodingDropdown = encodingDropdown == field ? nil : field
    }

    /// A screen-level popup, anchored to the field's real bounds. It is not
    /// contained by the drawer's glass effect, layout or gesture region.
    private func encodingDropdownLayer(anchors: [EncodingField: Anchor<CGRect>]) -> some View {
        GeometryReader { geo in
            ZStack {
                // Keep the presentation host alive and full-sized on dismissal.
                Color.clear.allowsHitTesting(false)
                if let field = encodingDropdown,
                   viewModel.activePanel == .bitrate,
                   !isTopLocked, !viewModel.isSwitchingLens, !viewModel.isSwitchingMic,
                   let anchor = anchors[field] {
                    let rect = geo[anchor]
                    let count = field == .codec ? VideoCodecOption.availableCases.count : availableBitrates.count
                    let height = CGFloat(count) * 44 + 8
                    let width = max(156, rect.width)
                    let minY = ScreenGeometry.topPadding(in: geo) + height / 2
                    let maxY = max(minY, geo.size.height - ScreenGeometry.bottomPadding(in: geo) - height / 2)
                    let y = min(maxY, max(minY, rect.minY - height / 2 - 6))
                    let minX = ScreenGeometry.leadingPadding(in: geo) + width / 2
                    let maxX = max(minX, geo.size.width - ScreenGeometry.trailingPadding(in: geo) - width / 2)
                    let x = min(maxX, max(minX, rect.midX))

                    // The backdrop is above every HUD control; a missed tap
                    // dismisses only this popup, never changes a camera setting.
                    Color.clear
                        .contentShape(Rectangle())
                        .onTapGesture { encodingDropdown = nil }
                        .accessibilityHidden(true)

                    encodingDropdownContent(field)
                        .frame(width: width, height: height)
                        .offset(x: x - geo.size.width / 2,
                                y: y - geo.size.height / 2)
                        .id(field)
                        .transition(windowTransition)
                        .zIndex(1)
                }
            }
            .frame(width: geo.size.width, height: geo.size.height)
            .animation(windowMotion(isPresented: encodingDropdown != nil), value: encodingDropdown)
            .allowsHitTesting(encodingDropdown != nil && viewModel.activePanel == .bitrate && !isTopLocked && !viewModel.isSwitchingLens && !viewModel.isSwitchingMic)
        }
    }

    @ViewBuilder
    private func encodingDropdownContent(_ field: EncodingField) -> some View {
        switch field {
        case .codec:
            encodingOptionList(VideoCodecOption.availableCases, selection: viewModel.selectedCodec,
                               title: { $0.displayName }, select: selectVideoCodec)
        case .bitrate:
            encodingOptionList(availableBitrates, selection: viewModel.selectedBitrate,
                               title: { $0.displayName }, select: selectBitrate)
        }
    }

    private func encodingOptionList<T: Hashable>(
        _ options: [T], selection: T, title: @escaping (T) -> String, select: @escaping (T) -> Void
    ) -> some View {
        VStack(spacing: 0) {
            ForEach(options, id: \.self) { option in
                Button {
                    // Dismiss unconditionally, including when reselecting
                    // the current option. A no-op must never leave a popup open.
                    encodingDropdown = nil
                    Haptics.selection()
                    if option != selection { select(option) }
                } label: {
                    HStack(spacing: 8) {
                        Text(title(option))
                            .font(.appFont(.medium, size: 13))
                            .lineLimit(1)
                            .minimumScaleFactor(0.8)
                        Spacer(minLength: 4)
                        Image(systemName: "checkmark")
                            .font(.system(size: 11, weight: .semibold))
                            .opacity(option == selection ? 1 : 0)
                            .accessibilityHidden(true)
                    }
                    .foregroundColor(OwLensTheme.textPrimary)
                    .padding(.horizontal, 10)
                    .frame(height: 44)
                    .contentShape(Rectangle())
                }
                .buttonStyle(EncodingOptionButtonStyle())
                .accessibilityAddTraits(option == selection ? .isSelected : [])
            }
        }
        .padding(4)
        .glassPanel(cornerRadius: OwLensTheme.radiusXl, border: OwLensTheme.glassBorderActive,
                    background: OwLensTheme.glassBaseHeavy)
        .contentShape(RoundedRectangle(cornerRadius: OwLensTheme.radiusXl))
        .shadow(color: .black.opacity(0.35), radius: 12, y: 5)
        .accessibilityAction(.escape) { encodingDropdown = nil }
    }

    private func selectVideoCodec(_ codec: VideoCodecOption) {
        guard !isTopLocked, !viewModel.isSwitchingLens, !viewModel.isSwitchingMic,
              VideoCodecOption.availableCases.contains(codec) else { return }
        if codec != .hevc && viewModel.selectedFormat.requiresHEVC { viewModel.selectedFormat = .hd169 }
        viewModel.selectedCodec = codec
    }

    private func selectBitrate(_ bitrate: BitratePreset) {
        guard !isTopLocked, !viewModel.isSwitchingLens, !viewModel.isSwitchingMic,
              viewModel.selectedCodec == .hevc,
              bitrate.rawValue <= viewModel.selectedFormat.maxBitratePreset.rawValue else { return }
        viewModel.selectedBitrate = bitrate
    }

    private var micDrawerContent: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Text("AUDIO INPUT")
                    .font(.appMono(.semiBold, size: 9))
                    .foregroundColor(OwLensTheme.textSecondary)
                    .tracking(1.5)
                Spacer(minLength: 4)
                audioFormatPill
                if viewModel.isSwitchingMic {
                    ProgressView()
                        .tint(.white)
                        .scaleEffect(0.7)
                        .accessibilityLabel("Configuring audio")
                }
                drawerCloseButton
            }
            .frame(height: 44)

            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    ForEach(viewModel.audioSources) { src in
                        let isSelected = src.portUID == nil ? viewModel.audioInputPreference.muted :
                            viewModel.selectedAudioSource.id == src.id
                        Button {
                            Haptics.selection()
                            viewModel.chooseAudioSource(src)
                        } label: {
                            HStack(spacing: 5) {
                                Image(systemName: src.portUID == nil ? "mic.slash" : "mic.fill")
                                    .font(.system(size: 11))
                                    .accessibilityHidden(true)
                                Text(src.name)
                                    .font(.appFont(isSelected ? .semiBold : .regular, size: 12))
                            }
                            .foregroundColor(isSelected ? OwLensTheme.selectedInk : OwLensTheme.textPrimary)
                            .padding(.horizontal, 12)
                            .frame(height: 32)
                            .glassSelection(selected: isSelected, radius: 9)
                            .frame(height: 44)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityAddTraits(isSelected ? .isSelected : [])
                    }
                }
            }
            .disabled(viewModel.isSwitchingMic || viewModel.isSwitchingLens || isTopLocked)
            .opacity(viewModel.isSwitchingMic ? 0.55 : 1)

            if viewModel.isMicUnavailable && !viewModel.isSwitchingMic {
                Text("Mic unavailable · select an input to retry")
                    .font(.appFont(.regular, size: 10))
                    .foregroundColor(OwLensTheme.amberWarning)
            }


        }
    }

    /// Match the log-profile pill: one tap cycles the current recording format.
    private var audioFormatPill: some View {
        let lossless = viewModel.preferences.audioCodec == AudioCodecOption.pcm.rawValue
        let disabled = viewModel.isSwitchingMic || viewModel.isSwitchingLens || isTopLocked
        return cyclingGlassPill(
            title: lossless ? "LOSSLESS" : "LOSSY",
            width: 70,
            disabled: disabled,
            accessibilityTitle: "Audio recording format",
            accessibilityValue: lossless ? "Lossless PCM" : "Lossy AAC"
        ) {
            viewModel.selectAudioCodec(lossless ? .aac : .pcm)
        }
    }

    /// Shared native glass appearance and touch behavior for compact cycling controls.
    private func cyclingGlassPill(
        title: String, width: CGFloat, disabled: Bool,
        accessibilityTitle: String, accessibilityValue: String,
        action: @escaping () -> Void
    ) -> some View {
        Button {
            Haptics.selection()
            action()
        } label: {
            Text(title)
                .font(.appFont(.bold, size: 11))
                .foregroundColor(disabled ? OwLensTheme.textDisabled : OwLensTheme.textPrimary)
                .lineLimit(1)
                .frame(width: width, height: 30)
                .glassPanel(cornerRadius: OwLensTheme.radiusCard, interactive: !disabled)
                .frame(height: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(disabled)
        .accessibilityLabel(accessibilityTitle)
        .accessibilityValue(accessibilityValue)
        .accessibilityHint("Tap to switch")
    }

    private var saveDrawerContent: some View {
        VStack(alignment: .leading, spacing: 10) {
            drawerHeader(title: "DESTINATION")

            HStack(spacing: 6) {
                ForEach(VideoSaveDestination.allCases) { dest in
                    let isSelected = viewModel.selectedSaveDestination == dest
                    Button {
                        Haptics.selection()
                        viewModel.chooseSaveDestination(dest)
                    } label: {
                        HStack(spacing: 6) {
                            Image(systemName: saveDestinationIcon(dest))
                                .font(.system(size: 12))
                            Text(dest.label)
                                .font(.appFont(isSelected ? .semiBold : .regular, size: 11))
                        }
                        .foregroundColor(isSelected ? OwLensTheme.selectedInk : OwLensTheme.textPrimary)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 10)
                        .glassSelection(selected: isSelected, radius: OwLensTheme.radiusCard)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
            }

        }
    }

    private var lensDrawerContent: some View {
        VStack(alignment: .leading, spacing: 10) {
            drawerHeader(title: "LENS")

            HStack(spacing: 6) {
                ForEach(viewModel.availableLenses) { lens in
                    let isSelected = viewModel.selectedLens?.id == lens.id
                    Button {
                        Haptics.selection()
                        viewModel.selectedLens = lens
                    } label: {
                        VStack(spacing: 2) {
                            Text(lens.shortLabel)
                                .font(.appFont(isSelected ? .semiBold : .regular, size: 12))
                                .foregroundColor(isSelected ? OwLensTheme.selectedInk : OwLensTheme.textPrimary)
                            Text(lens.name)
                                .font(.appFont(.regular, size: 8))
                                .foregroundColor(isSelected ? OwLensTheme.selectedInk.opacity(0.5) : OwLensTheme.textMuted)
                                .lineLimit(1)
                        }
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 8)
                        .glassSelection(selected: isSelected, radius: OwLensTheme.radiusCard)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .disabled(viewModel.isSwitchingLens)
                }
            }
        }
    }

    // MARK: - Drawer Common Helpers

    private func drawerHeader(title: String) -> some View {
        HStack {
            Text(title)
                .font(.appMono(.semiBold, size: 9))
                .foregroundColor(OwLensTheme.textMuted)
                .tracking(1.5)

            Spacer()

            drawerCloseButton
        }
        .frame(height: 44)
    }

    private var drawerCloseButton: some View {
        Button {
            Haptics.selection()
            viewModel.activePanel = nil
        } label: {
            Image(systemName: "xmark")
                .font(.system(size: 9, weight: .semibold))
                .foregroundColor(OwLensTheme.textSecondary)
                .frame(width: 44, height: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Close panel")
    }

    private func drawerHeaderRow(title: String, isAutoOn: Binding<Bool>, autoLabel: String) -> some View {
        HStack(spacing: 8) {
            Text(title)
                .font(.appMono(.semiBold, size: 9))
                .foregroundColor(OwLensTheme.textMuted)
                .tracking(1.5)

            Spacer()

            Button {
                Haptics.selection()
                isAutoOn.wrappedValue.toggle()
            } label: {
                HStack(spacing: 4) {
                    Circle()
                        .fill(isAutoOn.wrappedValue ? OwLensTheme.audioNominal : OwLensTheme.textDisabled)
                        .frame(width: 6, height: 6)
                    Text(autoLabel)
                        .font(.appMono(.bold, size: 9))
                        .foregroundColor(isAutoOn.wrappedValue ? OwLensTheme.selectedInk : OwLensTheme.textMuted)
                }
                .padding(.horizontal, 9)
                .padding(.vertical, 5)
                .glassPill(isSelected: isAutoOn.wrappedValue)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            drawerCloseButton
        }
        .frame(height: 44)
    }

    private func stopStepper(
        index: Binding<Int>,
        count: Int,
        label: String,
        onNudge: @escaping (Int) -> Void
    ) -> some View {
        let maxIndex = max(0, count - 1)
        return HStack(spacing: 8) {
            Button {
                Haptics.impact(.light)
                onNudge(-1)
            } label: {
                Image(systemName: "minus")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundColor(OwLensTheme.textPrimary)
                    .frame(width: 32, height: 32)
                    .glassCircle()
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .frame(width: 44, height: 44)
            .disabled(index.wrappedValue <= 0)

            Slider(
                value: Binding(
                    get: { Double(index.wrappedValue) },
                    set: { index.wrappedValue = Int($0.rounded()) }
                ),
                in: 0...Double(maxIndex),
                step: 1
            )
            .tint(OwLensTheme.textPrimary)

            Button {
                Haptics.impact(.light)
                onNudge(1)
            } label: {
                Image(systemName: "plus")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundColor(OwLensTheme.textPrimary)
                    .frame(width: 32, height: 32)
                    .glassCircle()
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .frame(width: 44, height: 44)
            .disabled(index.wrappedValue >= maxIndex)

            Text(label)
                .font(.appMono(.semiBold, size: 13))
                .foregroundColor(OwLensTheme.textPrimary)
                .frame(width: 58, alignment: .trailing)
        }
    }

    private var shutterStepper: some View {
        HStack(spacing: 8) {
            Button {
                Haptics.impact(.light)
                viewModel.nudgeShutterAngle(-1)
            } label: {
                Image(systemName: "minus")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundColor(OwLensTheme.textPrimary)
                    .frame(width: 32, height: 32)
                    .glassCircle()
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .frame(width: 44, height: 44)
            .disabled(viewModel.shutterValue <= viewModel.shutterRange.lowerBound)

            Slider(value: Binding(get: { viewModel.shutterValue }, set: {
                viewModel.setShutterAngleWithSnapping($0)
            }), in: viewModel.shutterRange)
            .tint(OwLensTheme.textPrimary)

            Button {
                Haptics.impact(.light)
                viewModel.nudgeShutterAngle(1)
            } label: {
                Image(systemName: "plus")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundColor(OwLensTheme.textPrimary)
                    .frame(width: 32, height: 32)
                    .glassCircle()
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .frame(width: 44, height: 44)
            .disabled(viewModel.shutterValue >= viewModel.shutterRange.upperBound)

            VStack(alignment: .trailing, spacing: 1) {
                Text(String(format: "%.0f°", viewModel.shutterValue))
                    .font(.appMono(.semiBold, size: 12))
                    .foregroundColor(OwLensTheme.textPrimary)
                Text(viewModel.shutterSpeedText)
                    .font(.appMono(.regular, size: 8.5))
                    .foregroundColor(OwLensTheme.textSecondary)
            }
            .frame(width: 58, alignment: .trailing)
        }
    }

    private var tintStepper: some View {
        HStack(spacing: 8) {
            Button {
                Haptics.impact(.light)
                viewModel.nudgeTint(-5)
            } label: {
                Image(systemName: "minus")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundColor(OwLensTheme.textPrimary)
                    .frame(width: 32, height: 32)
                    .glassCircle()
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .frame(width: 44, height: 44)
            .disabled(viewModel.wbTint <= -50)

            Slider(value: $viewModel.wbTint, in: -50.0...50.0, step: 1.0)
                .tint(OwLensTheme.textPrimary)

            Button {
                Haptics.impact(.light)
                viewModel.nudgeTint(5)
            } label: {
                Image(systemName: "plus")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundColor(OwLensTheme.textPrimary)
                    .frame(width: 32, height: 32)
                    .glassCircle()
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .frame(width: 44, height: 44)
            .disabled(viewModel.wbTint >= 50)

            Text(String(format: "%+.0f", viewModel.wbTint))
                .font(.appMono(.semiBold, size: 12))
                .foregroundColor(viewModel.wbTint == 0 ? OwLensTheme.textSecondary : (viewModel.wbTint > 0 ? Color(red: 1.0, green: 0.45, blue: 0.75) : Color(red: 0.4, green: 0.9, blue: 0.5)))
                .frame(width: 58, alignment: .trailing)
        }
    }

    private var focusStepper: some View {
        HStack(spacing: 4) {
            focusNudgeButton(symbol: "minus", label: "Decrease lens position",
                             disabled: viewModel.focusLensPosition <= 0, delta: -1)

            Slider(value: Binding(get: { viewModel.focusLensPosition }, set: { viewModel.adjustFocus($0) }), in: 0...1)
                .tint(OwLensTheme.textPrimary)
                .accessibilityLabel("Manual lens position")

            focusNudgeButton(symbol: "plus", label: "Increase lens position",
                             disabled: viewModel.focusLensPosition >= 1, delta: 1)

            Text(String(format: "%.2f", viewModel.focusLensPosition))
                .font(.appMono(.semiBold, size: 12))
                .foregroundColor(OwLensTheme.textPrimary)
                .monospacedDigit()
                .frame(width: 38, alignment: .trailing)
                .accessibilityLabel("Lens position")
        }
    }

    private func focusNudgeButton(symbol: String, label: String, disabled: Bool, delta: Float) -> some View {
        Button {
            Haptics.impact(.light)
            viewModel.nudgeFocus(delta)
        } label: {
            Image(systemName: symbol)
                .font(.system(size: 12, weight: .semibold))
                .foregroundColor(disabled ? OwLensTheme.textDisabled : OwLensTheme.textPrimary)
                .frame(width: 26, height: 26)
                .background(Color.white.opacity(0.08), in: Circle())
                .frame(width: 44, height: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label)
        .disabled(disabled)
    }

    // MARK: - Right Record Grip

    private func rightRecordGrip(in geo: GeometryProxy) -> some View {
        let safeTrailing = ScreenGeometry.trailingPadding(in: geo)

        return ZStack(alignment: .trailing) {
            // Shutter / Record Trigger
            recordButton
                .frame(maxHeight: .infinity, alignment: .center)

            // Keep the memory control in the thumb-accessible grip, away from top telemetry.
            // Hide it while a drawer is open so it cannot intercept drawer interactions.
            rememberSettingsButton
                .frame(width: 104)
                .alignmentGuide(VerticalAlignment.center) { d in
                    d[.top] - 44
                }
                .opacity(viewModel.activePanel == nil ? 1 : 0)
                .allowsHitTesting(viewModel.activePanel == nil)
                .accessibilityHidden(viewModel.activePanel != nil)
                .animation(reduceMotion ? nil : .easeInOut(duration: 0.16), value: viewModel.activePanel == nil)

            // Match the bare bookmark control below Record, including its
            // 44×40 hit area. Keep scopes clear of the top telemetry bar.
            Group {
                if geo.size.height >= 470 {
                    VStack(spacing: 6) {
                        if viewModel.showScopes {
                            ScopesContainerView(monitor: viewModel.scopeMonitor, mode: "Both")
                        }
                        screenDimmingButton.frame(width: 104)
                    }
                } else {
                    HStack(alignment: .bottom, spacing: 8) {
                        if viewModel.showScopes {
                            ScopesContainerView(monitor: viewModel.scopeMonitor, mode: "Both")
                        }
                        screenDimmingButton.frame(width: 104)
                    }
                }
            }
            .alignmentGuide(VerticalAlignment.center) { d in d[.bottom] + 46 }
        }
        .padding(.trailing, safeTrailing)
    }

    private var screenDimmingButton: some View {
        let dimmed = viewModel.isScreenDimmed
        return Button {
            Haptics.selection()
            viewModel.toggleScreenDimming()
        } label: {
            Image(systemName: dimmed ? "sun.min.fill" : "sun.max")
                .font(.system(size: 15, weight: .medium))
                .foregroundColor(dimmed ? OwLensTheme.audioNominal : OwLensTheme.textSecondary)
                .shadow(color: .black.opacity(0.65), radius: 2)
                .frame(width: 44, height: 40)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Screen dimming")
        .accessibilityValue(dimmed ? "On" : "Off")
        .accessibilityHint(dimmed ? "Restore previous brightness" : "Dim screen to at most 15 percent")
        .accessibilityAddTraits(dimmed ? .isSelected : [])
    }

    private var rememberSettingsButton: some View {
        let enabled = viewModel.preferences.rememberSettings
        let unavailable = viewModel.isRecording || viewModel.isSaving ||
            viewModel.isSwitchingLens || viewModel.isSwitchingMic

        return Button {
            Haptics.selection()
            viewModel.toggleRememberSettings()
        } label: {
            Image(systemName: enabled ? "bookmark.fill" : "bookmark")
                .font(.system(size: 15, weight: .medium))
                .foregroundColor(enabled ? OwLensTheme.audioNominal : OwLensTheme.textSecondary)
                .shadow(color: .black.opacity(0.65), radius: 2)
                .frame(width: 44, height: 40)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Remember last settings")
        .accessibilityValue(enabled ? "On" : "Off")
        .accessibilityAddTraits(enabled ? .isSelected : [])
        .accessibilityHint("Restores your camera configuration on the next launch")
        .disabled(unavailable)
        .opacity(unavailable ? 0.5 : 1)
    }

    // MARK: - Lens Switcher & Zoom Wheel Layer (Underneath all other UI)

    private func lensAndZoomWheelLayer(in geo: GeometryProxy) -> some View {
        let safeTrailing = ScreenGeometry.trailingPadding(in: geo)

        return HStack(spacing: 0) {
            Spacer()
            LensAndZoomWheelControl(viewModel: viewModel, zoomMonitor: viewModel.zoomMonitor)
                .padding(.trailing, safeTrailing + 104 + 12)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .center)
    }

    private var recordButton: some View {
        Button {
            viewModel.toggleRecording()
        } label: {
            ZStack {
                // Outer Ring with subtle pulsing glow when recording
                Circle()
                    .strokeBorder(viewModel.isRecording ? OwLensTheme.recordingRed : OwLensTheme.textPrimary, lineWidth: 2.5)
                    .frame(width: 64, height: 64)
                    .shadow(color: viewModel.isRecording ? OwLensTheme.recordingRed.opacity(0.65) : Color.black.opacity(0.3), radius: viewModel.isRecording ? 10 : 3)

                if viewModel.isSaving {
                    ProgressView()
                        .progressViewStyle(CircularProgressViewStyle(tint: .white))
                        .scaleEffect(1.2)
                } else if viewModel.isRecording {
                    // Red Stop Square
                    RoundedRectangle(cornerRadius: 5, style: .continuous)
                        .fill(OwLensTheme.recordingRed)
                        .frame(width: 22, height: 22)
                } else {
                    // Inner Record Circle
                    Circle()
                        .fill(
                            viewModel.isDeviceUnsupportedForLog
                                ? Color.gray.opacity(0.3)
                                : OwLensTheme.recordingRed
                        )
                        .frame(width: 48, height: 48)
                }
            }
            .frame(width: 68, height: 68)
            .glassCircle(interactive: !viewModel.isSaving && !viewModel.isDeviceUnsupportedForLog)
            .frame(width: 104, height: 68)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(viewModel.isSaving ? "Saving recording" : (viewModel.isRecording ? "Stop recording" : "Start recording"))
        .disabled(viewModel.isDeviceUnsupportedForLog || viewModel.isSaving ||
                  viewModel.isSwitchingLens || viewModel.isSwitchingMic)
    }

    // MARK: - Utilities & Formatters

    private func toggleSaveDestination() {
        guard !viewModel.isRecording else { return }
        let next: VideoSaveDestination = viewModel.selectedSaveDestination == .photos ? .files : .photos
        viewModel.chooseSaveDestination(next)
    }

    private func saveDestinationIcon(_ destination: VideoSaveDestination) -> String {
        switch destination {
        case .photos: return "photo.on.rectangle"
        case .files: return "folder"
        }
    }

    private var micShortName: String {
        if viewModel.isMicUnavailable { return "NO MIC" }
        let name = viewModel.selectedAudioSource.name
        if name.isEmpty || viewModel.selectedAudioSource.portUID == nil { return "MIC" }
        if name == "Built-in Mic" || name == "iPhone" || name == "Built-In Microphone" { return "BUILT-IN" }
        if name.count <= 8 { return name.uppercased() }
        return String(name.prefix(7)).uppercased() + "…"
    }

    private var thermalColor: Color {
        switch viewModel.thermalState {
        case .fair: return OwLensTheme.textSecondary
        case .serious: return OwLensTheme.textPrimary
        case .critical: return OwLensTheme.recordingRed
        default: return OwLensTheme.textMuted
        }
    }

    private var thermalMessage: String {
        switch viewModel.thermalState {
        case .fair: return "Device Warming"
        case .serious: return "Device hot — monitoring reduced, recording quality unchanged"
        case .critical: return "Critical temperature — cool device before recording"
        default: return ""
        }
    }
}

private enum EncodingField: Hashable { case codec, bitrate }

private struct EncodingFieldAnchorKey: PreferenceKey {
    static var defaultValue: [EncodingField: Anchor<CGRect>] { [:] }

    static func reduce(value: inout [EncodingField: Anchor<CGRect>],
                       nextValue: () -> [EncodingField: Anchor<CGRect>]) {
        value.merge(nextValue(), uniquingKeysWith: { _, new in new })
    }
}

private struct EncodingOptionButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label.background {
            RoundedRectangle(cornerRadius: 8)
                .fill(Color.white.opacity(configuration.isPressed ? 0.18 : 0))
                .allowsHitTesting(false)
        }
    }
}

private struct EncodingMenuControl: View {
    let title: String
    let value: String
    let field: EncodingField?
    let expanded: Bool
    let enabled: Bool
    let action: () -> Void

    private var icon: String {
        guard enabled else { return "lock" }
        guard field != nil else { return "arrow.triangle.2.circlepath" }
        return expanded ? "chevron.up" : "chevron.down"
    }

    var body: some View {
        Button(action: action) {
            HStack(spacing: 4) {
                VStack(alignment: .leading, spacing: 3) {
                    Text(title)
                        .font(.appMono(.medium, size: 9))
                        .foregroundColor(OwLensTheme.textSecondary)
                    Text(value)
                        .font(.appFont(.semiBold, size: 13))
                        .foregroundColor(OwLensTheme.textPrimary)
                        .lineLimit(1)
                        .minimumScaleFactor(0.8)
                }
                Spacer(minLength: 0)
                Image(systemName: icon)
                    .font(.system(size: 10, weight: .medium))
                    .foregroundColor(OwLensTheme.textSecondary)
                    .accessibilityHidden(true)
            }
            .padding(.horizontal, 9)
            .frame(height: 44)
            .frame(maxWidth: .infinity)
            .glassPanel(cornerRadius: OwLensTheme.radiusCard,
                        border: expanded ? Color.white.opacity(0.45) : OwLensTheme.glassBorder,
                        background: expanded ? OwLensTheme.glassBaseLight : OwLensTheme.glassBase,
                        interactive: enabled)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!enabled)
        .opacity(enabled ? 1 : 0.6)
        .accessibilityLabel(title)
        .accessibilityValue(value + (expanded ? ", expanded" : ""))
        .accessibilityHint(field == nil ? "Switches between 4:2:0 and 4:2:2" :
                            (enabled ? "Opens available options" : "Fixed by codec"))
        .anchorPreference(key: EncodingFieldAnchorKey.self, value: .bounds) { anchor in
            guard let field else { return [:] }
            return [field: anchor]
        }
    }
}

private enum LUTDropdownField: Hashable { case picker, options }

private struct LUTFieldAnchorKey: PreferenceKey {
    static let defaultValue: [LUTDropdownField: Anchor<CGRect>] = [:]
    static func reduce(value: inout Value, nextValue: () -> Value) {
        value.merge(nextValue(), uniquingKeysWith: { $1 })
    }
}

private struct LUTMenuControl: View {
    let title: String
    let value: String
    let field: LUTDropdownField
    let expanded: Bool
    let enabled: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 4) {
                VStack(alignment: .leading, spacing: 3) {
                    Text(title)
                        .font(.appMono(.medium, size: 9))
                        .foregroundColor(OwLensTheme.textSecondary)
                    Text(value)
                        .font(.appFont(.semiBold, size: 13))
                        .foregroundColor(OwLensTheme.textPrimary)
                        .lineLimit(1)
                        .minimumScaleFactor(0.8)
                }
                Spacer(minLength: 0)
                Image(systemName: enabled ? (expanded ? "chevron.up" : "chevron.down") : "lock")
                    .font(.system(size: 10, weight: .medium))
                    .foregroundColor(OwLensTheme.textSecondary)
                    .accessibilityHidden(true)
            }
            .padding(.horizontal, 9)
            .frame(height: 44)
            .frame(maxWidth: .infinity)
            .glassPanel(cornerRadius: OwLensTheme.radiusCard,
                        border: expanded ? Color.white.opacity(0.45) : OwLensTheme.glassBorder,
                        background: expanded ? OwLensTheme.glassBaseLight : OwLensTheme.glassBase,
                        interactive: enabled)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!enabled)
        .opacity(enabled ? 1 : 0.6)
        .accessibilityLabel(title)
        .accessibilityValue(value + (expanded ? ", expanded" : ""))
        .accessibilityHint("Opens available options")
        .anchorPreference(key: LUTFieldAnchorKey.self, value: .bounds) { anchor in
            [field: anchor]
        }
    }
}

// MARK: - iPhone Cinema Lens Switcher & Smooth Circular Zoom Wheel

private struct LensAndZoomWheelControl: View {
    @ObservedObject var viewModel: CameraViewModel
    @ObservedObject var zoomMonitor: ZoomMonitor

    @State private var isArcDragging: Bool = false
    @State private var arcDragInitialY: CGFloat = 0.0
    @State private var arcDragStartZoom: CGFloat = 1.0
    @State private var arcLastHapticStep: Int = 0

    /// Lenses sorted descending so Tele (2x) is on TOP, Wide (1x) in MIDDLE, Ultra-Wide (.5) on BOTTOM.
    private var orderedLenses: [LensOption] {
        viewModel.availableLenses.sorted(by: { $0.baseMultiplier > $1.baseMultiplier })
    }

    private var isExpanded: Bool {
        zoomMonitor.isSwitcherExpanded
    }

    var body: some View {
        HStack(alignment: .center, spacing: 6) {
            if isExpanded || zoomMonitor.isWheelActive {
                tinyZoomReadout
                    .transition(.opacity)

                circularArcWheel
                    .transition(.opacity.combined(with: .scale(scale: 0.95)))
            }

            verticalLensButtons
        }
        .animation(.smooth(duration: 0.28), value: isExpanded)
        .animation(.smooth(duration: 0.28), value: zoomMonitor.isWheelActive)
        .onChange(of: viewModel.activePanel) { _, panel in
            if panel != nil && isExpanded {
                withAnimation(.smooth(duration: 0.24)) {
                    zoomMonitor.hideWheelAndSwitcher()
                }
            }
        }
    }

    // MARK: - Vertical Lens Buttons

    private var verticalLensButtons: some View {
        VStack(spacing: 4) {
            ForEach(orderedLenses) { lens in
                let isSelected = (viewModel.selectedLens?.id == lens.id) || (viewModel.selectedLens == nil && lens.baseMultiplier == 1.0)
                if isExpanded || isSelected {
                    LensButtonView(
                        lens: lens,
                        isSelected: isSelected,
                        viewModel: viewModel,
                        zoomMonitor: zoomMonitor,
                        onTap: {
                            if isSelected {
                                zoomMonitor.toggleSwitcher()
                            } else {
                                handleSelectOtherLens(lens)
                            }
                        },
                        onDragStart: {
                            zoomMonitor.cancelDismiss()
                            if !zoomMonitor.isSwitcherExpanded {
                                withAnimation(.smooth(duration: 0.28)) {
                                    zoomMonitor.showWheelAndSwitcher()
                                }
                            }
                        },
                        onDragEnd: {
                            zoomMonitor.scheduleDismiss(delaySeconds: 2.5)
                        }
                    )
                    .transition(
                        .asymmetric(
                            insertion: .opacity.combined(with: .scale(scale: 0.5)),
                            removal: .opacity.combined(with: .scale(scale: 0.5))
                        )
                    )
                }
            }
        }
        .padding(.horizontal, 3)
        .padding(.vertical, 4)
        .owGlassGroup()
        .animation(.smooth(duration: 0.32), value: isExpanded)
        .animation(.smooth(duration: 0.28), value: viewModel.selectedLens?.id)
    }

    private func handleSelectOtherLens(_ lens: LensOption) {
        guard !viewModel.isSwitchingLens else { return }

        if viewModel.isRecording {
            Haptics.notification(.warning)
            viewModel.activeToast = "Lens locked during recording"
            zoomMonitor.scheduleDismiss(delaySeconds: 3.5)
        } else {
            Haptics.selection()
            withAnimation(.smooth(duration: 0.28)) {
                viewModel.selectedLens = lens
                zoomMonitor.resetZoom()
            }
            zoomMonitor.scheduleDismiss(delaySeconds: 3.5)
        }
    }

    // MARK: - Tiny Zoom Readout

    private var tinyZoomReadout: some View {
        Button {
            Haptics.selection()
            if zoomMonitor.zoomFactor > 1.02 {
                withAnimation(.smooth(duration: 0.25)) {
                    zoomMonitor.resetZoom()
                }
                zoomMonitor.scheduleDismiss(delaySeconds: 3.5)
            } else {
                withAnimation(.smooth(duration: 0.25)) {
                    zoomMonitor.hideWheelAndSwitcher()
                }
            }
        } label: {
            VStack(alignment: .trailing, spacing: 1) {
                Text(zoomMonitor.effectiveZoomString(baseMultiplier: viewModel.selectedLens?.baseMultiplier ?? 1.0))
                    .font(.appMono(.bold, size: 12))
                    .foregroundColor(OwLensTheme.accent)
                    .shadow(color: Color.black.opacity(0.8), radius: 2)

                Text(zoomMonitor.equivalentFocalLengthString(deviceType: viewModel.selectedLens?.deviceType))
                    .font(.appMono(.medium, size: 9))
                    .foregroundColor(.white.opacity(0.70))
                    .shadow(color: Color.black.opacity(0.8), radius: 2)
            }
            .padding(6)
            .glassPanel(interactive: true)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    // MARK: - Circular Arc Wheel (With ample margins - no left clipping)

    private var circularArcWheel: some View {
        ZStack {
            Canvas { context, size in
                let height = size.height
                let cy = height * 0.5
                let radius: CGFloat = 110.0
                // Center cx is at 140, so apex (cx - radius) is at X = 30.0 pt (comfortably inside width 96)
                let cx: CGFloat = 140.0

                // 1. Arc background track
                var arcPath = Path()
                let maxAngleDeg: CGFloat = 36.0
                let startAngle = Angle.degrees(Double(180.0 - maxAngleDeg))
                let endAngle = Angle.degrees(Double(180.0 + maxAngleDeg))
                arcPath.addArc(
                    center: CGPoint(x: cx, y: cy),
                    radius: radius,
                    startAngle: startAngle,
                    endAngle: endAngle,
                    clockwise: false
                )
                context.stroke(
                    arcPath,
                    with: .color(Color.white.opacity(0.15)),
                    lineWidth: 1.0
                )

                // 2. Ticks from 1.0 to 2.0 at 0.05 step
                let currentZoom = zoomMonitor.zoomFactor
                let anglePerUnit: CGFloat = 65.0

                for i in 0...20 {
                    let tickVal = 1.0 + CGFloat(i) * 0.05
                    let deltaThetaDeg = (tickVal - currentZoom) * anglePerUnit
                    guard abs(deltaThetaDeg) <= maxAngleDeg else { continue }

                    let rad = deltaThetaDeg * .pi / 180.0
                    let cosR = cos(rad)
                    let sinR = sin(rad)

                    let isKeyStop = (i == 0 || i == 10 || i == 20)
                    let isTenth = (i % 2 == 0)

                    let tickLength: CGFloat = isKeyStop ? 12.0 : (isTenth ? 8.0 : 5.0)
                    let strokeWidth: CGFloat = isKeyStop ? 2.0 : (isTenth ? 1.4 : 1.0)

                    let pOuter = CGPoint(
                        x: cx - radius * cosR,
                        y: cy - radius * sinR
                    )
                    let pInner = CGPoint(
                        x: cx - (radius - tickLength) * cosR,
                        y: cy - (radius - tickLength) * sinR
                    )

                    let normDist = abs(deltaThetaDeg) / maxAngleDeg
                    let edgeFade = max(0.0, 1.0 - pow(normDist, 2.5))

                    var tickPath = Path()
                    tickPath.move(to: pOuter)
                    tickPath.addLine(to: pInner)

                    let tickColor: Color
                    if isKeyStop {
                        tickColor = Color.white.opacity(edgeFade * 0.95)
                    } else if isTenth {
                        tickColor = Color.white.opacity(edgeFade * 0.65)
                    } else {
                        tickColor = Color.white.opacity(edgeFade * 0.35)
                    }

                    context.stroke(
                        tickPath,
                        with: .color(tickColor),
                        style: StrokeStyle(lineWidth: strokeWidth, lineCap: .round)
                    )
                }
            }
            .frame(width: 96, height: 210)

            // Fixed Center Needle Indicator (Apex at X = 30; needle runs from X = 12 to X = 28)
            HStack(spacing: 0) {
                Spacer().frame(width: 12)

                Circle()
                    .fill(OwLensTheme.accent)
                    .frame(width: 4, height: 4)
                    .shadow(color: OwLensTheme.accent.opacity(0.8), radius: 3)

                Rectangle()
                    .fill(OwLensTheme.accent)
                    .frame(width: 14, height: 2.5)
                    .cornerRadius(1.25)
                    .shadow(color: OwLensTheme.accent.opacity(0.6), radius: 2)

                Spacer(minLength: 0)
            }
            .frame(width: 96)
        }
        .frame(width: 96, height: 210)
        .contentShape(Rectangle())
        .gesture(arcWheelGesture)
    }

    // MARK: - Arc Wheel Drag Gesture

    private var arcWheelGesture: some Gesture {
        DragGesture(minimumDistance: 1, coordinateSpace: .global)
            .onChanged { value in
                if !isArcDragging {
                    isArcDragging = true
                    arcDragInitialY = value.location.y
                    arcDragStartZoom = zoomMonitor.zoomFactor
                    arcLastHapticStep = Int(round(arcDragStartZoom * 20))
                    zoomMonitor.cancelDismiss()
                }

                // PULLING DOWN ZOOMS IN (linear, direct, smooth, progressive):
                let deltaY = value.location.y - arcDragInitialY
                let sensitivity: CGFloat = 1.0 / 220.0
                let targetZoom = max(1.0, min(2.0, arcDragStartZoom + deltaY * sensitivity))
                zoomMonitor.setZoom(targetZoom)

                let step = Int(round(targetZoom * 20))
                if step != arcLastHapticStep {
                    Haptics.selection()
                    arcLastHapticStep = step
                }
            }
            .onEnded { _ in
                isArcDragging = false
                zoomMonitor.scheduleDismiss(delaySeconds: 2.5)
            }
    }
}

// MARK: - Isolated Lens Button (Seamless Tap & Drag Gesture Handling)

private struct LensButtonView: View {
    let lens: LensOption
    let isSelected: Bool
    @ObservedObject var viewModel: CameraViewModel
    @ObservedObject var zoomMonitor: ZoomMonitor
    let onTap: () -> Void
    let onDragStart: () -> Void
    let onDragEnd: () -> Void

    @State private var touchStartTime: CFTimeInterval = 0.0
    @State private var touchStartLocation: CGPoint = .zero
    @State private var isDragEngaged: Bool = false
    @State private var dragAnchorY: CGFloat = 0.0
    @State private var dragStartZoom: CGFloat = 1.0
    @State private var lastHapticStep: Int = 0

    private var isZoomed: Bool {
        isSelected && zoomMonitor.zoomFactor > 1.02
    }

    private var labelText: String {
        if isZoomed {
            return zoomMonitor.effectiveZoomString(baseMultiplier: lens.baseMultiplier)
        } else if lens.baseMultiplier == 0.5 {
            return "0.5"
        } else if lens.baseMultiplier == 1.0 {
            return "1"
        } else if lens.baseMultiplier == 2.0 {
            return "2"
        } else {
            return lens.shortLabel.replacingOccurrences(of: "×", with: "")
        }
    }

    var body: some View {
        Text(labelText)
            .font(isZoomed ? .appMono(.bold, size: 9) : .appFont(isSelected ? .bold : .medium, size: 11))
            .foregroundColor(isSelected ? .white : OwLensTheme.textSecondary)
            .lineLimit(1)
            .minimumScaleFactor(0.75)
            .frame(width: 32, height: 32)
            .glassCircle(selected: isSelected)
            .overlay {
                if isSelected {
                    Circle().strokeBorder(.white.opacity(isZoomed ? 0.9 : 0.5), lineWidth: isZoomed ? 1.5 : 0.8)
                        .allowsHitTesting(false)
                }
            }
            .contentShape(Circle())
        .gesture(lensGesture)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(labelText) \(lens.name)")
        .accessibilityAddTraits(isSelected ? [.isButton, .isSelected] : .isButton)
        .accessibilityHint(isSelected ? "Opens lens and zoom controls" : "Switches camera lens")
        .accessibilityAction(.default, onTap)
    }

    private var lensGesture: some Gesture {
        DragGesture(minimumDistance: 0, coordinateSpace: .global)
            .onChanged { value in
                let now = CACurrentMediaTime()
                if touchStartTime == 0 {
                    touchStartTime = now
                    touchStartLocation = value.location
                    dragStartZoom = zoomMonitor.zoomFactor
                    dragAnchorY = value.location.y
                    lastHapticStep = Int(round(dragStartZoom * 20))
                }

                let deltaY = value.location.y - touchStartLocation.y

                // Drag engages immediately when finger moves by 3pt (~0.75 mm), or on hold (> 0.25s)
                if !isDragEngaged {
                    if abs(deltaY) >= 3.0 || (now - touchStartTime >= 0.25) {
                        isDragEngaged = true
                        dragAnchorY = value.location.y // ZERO jump: anchor precisely where drag begins!
                        dragStartZoom = zoomMonitor.zoomFactor
                        lastHapticStep = Int(round(dragStartZoom * 20))
                        onDragStart()
                    }
                }

                if isDragEngaged {
                    // PULLING DOWN ZOOMS IN (linear, direct, smooth, progressive):
                    let pullDelta = value.location.y - dragAnchorY
                    let sensitivity: CGFloat = 1.0 / 220.0
                    let targetZoom = max(1.0, min(2.0, dragStartZoom + pullDelta * sensitivity))
                    zoomMonitor.setZoom(targetZoom)

                    let step = Int(round(targetZoom * 20))
                    if step != lastHapticStep {
                        Haptics.selection()
                        lastHapticStep = step
                    }
                }
            }
            .onEnded { value in
                let now = CACurrentMediaTime()
                let totalDelta = hypot(value.location.x - touchStartLocation.x, value.location.y - touchStartLocation.y)
                let duration = now - touchStartTime

                if isDragEngaged {
                    isDragEngaged = false
                    onDragEnd()
                } else if totalDelta < 8.0 && duration < 0.6 {
                    onTap()
                }

                touchStartTime = 0
                touchStartLocation = .zero
            }
    }
}

private struct ZebraStripeIcon: View {
    let isActive: Bool

    var body: some View {
        let stripeColor: Color = isActive ? .white : .gray
        Canvas { context, size in
            let bounds = CGRect(origin: .zero, size: size)
            context.clip(to: Path(roundedRect: bounds, cornerRadius: 2))
            context.fill(Path(bounds), with: .color(.black))
            for x in stride(from: -size.height, through: size.width, by: 6.0) {
                var stripe = Path()
                stripe.move(to: CGPoint(x: x, y: size.height))
                stripe.addLine(to: CGPoint(x: x + size.height, y: 0))
                context.stroke(stripe, with: .color(stripeColor), lineWidth: 3)
            }
        }
        .overlay(RoundedRectangle(cornerRadius: 2).strokeBorder(stripeColor.opacity(0.65), lineWidth: 0.7))
    }
}

/// Isolated scopes container, shielding the parent HUD from scope updates.
private struct ScopesContainerView: View {
    @ObservedObject var monitor: ScopeMonitor
    let mode: String

    var body: some View {
        ScopesOverlay(data: monitor.scopeData, mode: mode)
            .equatable()
    }
}

/// Isolated audio deck tile that re-renders only when the live VU meter updates,
/// shielding the parent HUD from 50–100 Hz CoreAudio buffer invalidations.
private struct AudioDeckTile: View {
    let width: CGFloat
    @ObservedObject var audioMonitor: AudioMonitor
    let isSelected: Bool
    let isDisabled: Bool
    let isMuted: Bool
    let isUnavailable: Bool
    let micShortName: String
    let showStereo: Bool
    let showClip: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            VStack(spacing: 2) {
                HStack(spacing: 3) {
                    Text("AUDIO")
                        .font(.appMono(.medium, size: 7))
                        .foregroundColor(isSelected ? OwLensTheme.selectedInk.opacity(0.50) : OwLensTheme.textMuted)
                    if !isMuted && !isUnavailable {
                        if showClip && audioMonitor.levels.clipped {
                            Text("CLIP").font(.appMono(.bold, size: 7)).foregroundColor(.red)
                        } else { Circle()
                            .fill(audioMonitor.level > 0.85 ? OwLensTheme.audioPeak : (audioMonitor.level > 0.60 ? OwLensTheme.audioWarning : OwLensTheme.audioNominal))
                            .frame(width: 3.5, height: 3.5) }
                    }
                }

                Text(micShortName)
                    .font(.appMono(.semiBold, size: 12))
                    .foregroundColor(isSelected ? OwLensTheme.selectedInk : (isDisabled ? OwLensTheme.textDisabled : OwLensTheme.textPrimary))
                    .lineLimit(1)
                    .minimumScaleFactor(0.75)

                if isMuted || isUnavailable {
                    Text(isMuted ? "MUTED" : "RETRY")
                        .font(.appMono(.regular, size: 7))
                        .foregroundColor(isSelected ? OwLensTheme.selectedInk.opacity(0.40) : OwLensTheme.textMuted)
                } else {
                    VStack(spacing: 1) {
                        if showStereo && audioMonitor.levels.channels > 1 {
                            meter(audioMonitor.levels.left, peak: audioMonitor.levels.leftPeak)
                            meter(audioMonitor.levels.right, peak: audioMonitor.levels.rightPeak)
                        } else {
                            meter(audioMonitor.level, peak: max(audioMonitor.levels.leftPeak, audioMonitor.levels.rightPeak))
                        }
                    }
                    .padding(.horizontal, 6)
                    .accessibilityLabel("Audio peak \(Int(AudioMonitor.dbFS(audioMonitor.level))) dBFS")
                }
            }
            .frame(width: width, height: 44)
            .glassDeckTile(selected: isSelected, disabled: isDisabled)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(isDisabled)
    }
    private func meter(_ value: Float, peak: Float) -> some View {
        GeometryReader { geo in
            ZStack(alignment: .leading) {
                Capsule().fill(Color.white.opacity(0.15))
                Capsule().fill(value >= 0.95 ? OwLensTheme.audioPeak : (value >= 0.5 ? OwLensTheme.audioWarning : OwLensTheme.audioNominal))
                    .frame(width: geo.size.width * min(1, max(0, AudioMonitor.meterFraction(value))))
                if peak > 0 {
                    Rectangle().fill(Color.white.opacity(0.8)).frame(width: 1)
                        .offset(x: max(0, min(geo.size.width - 1, geo.size.width * AudioMonitor.meterFraction(peak))))
                }
            }
        }.frame(height: 2.5)
    }
}
