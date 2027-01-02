import SwiftUI
import CoreMedia
import UIKit
import MetalKit
import QuartzCore
import os

/// Thread-safe texture delivery pipe from the Metal pipeline to MTKView.
/// Completely bypasses SwiftUI's view body evaluation loop at 24 fps,
/// scheduling direct layer updates onto the MTKView.
final class PreviewFeed: @unchecked Sendable {
    struct Frame {
        let log: LogFrameTexture
        let flipped180: Bool
        let timestamp: CMTime
    }

    private let lock = OSAllocatedUnfairLock()
    private var currentFrame: Frame?
    private weak var targetView: MTKView?
    private weak var coordinator: CameraPreviewView.Coordinator?
    private var isRenderScheduled = false

    func register(view: MTKView, coordinator: CameraPreviewView.Coordinator) {
        let frame = lock.withLock {
            self.targetView = view
            self.coordinator = coordinator
            return self.currentFrame
        }
        coordinator.currentFrame = frame
        coordinator.invalidateDraw()
        view.setNeedsDisplay()
    }

    // Old representables can dismantle after a new view has registered.
    func unregister(view: MTKView) {
        lock.withLock {
            guard self.targetView === view else { return }
            self.targetView = nil
            self.coordinator = nil
            self.isRenderScheduled = false
        }
    }

    /// Called on the main thread before a graph/lens restart. A new capture
    /// clock must not be compared against a previous graph's timestamp.
    func reset() {
        let (view, coord) = lock.withLock {
            currentFrame = nil
            return (targetView, coordinator)
        }
        coord?.currentFrame = nil
        coord?.invalidateDraw()
        view?.setNeedsDisplay()
    }

    @discardableResult
    func submit(_ frame: Frame) -> Bool {
        let (accepted, shouldSchedule) = lock.withLock {
            if let currentFrame, currentFrame.timestamp.isNumeric, frame.timestamp.isNumeric,
               frame.timestamp < currentFrame.timestamp { return (false, false) }
            currentFrame = frame
            guard targetView != nil, coordinator != nil, !isRenderScheduled else { return (true, false) }
            isRenderScheduled = true
            return (true, true)
        }
        guard shouldSchedule else { return accepted }

        let updateBlock = { [weak self] in
            guard let self else { return }
            let (frame, view, coord) = self.lock.withLock {
                self.isRenderScheduled = false
                return (self.currentFrame, self.targetView, self.coordinator)
            }

            if let frame, let coord, let view {
                coord.currentFrame = frame
                view.setNeedsDisplay()
            }
        }

        if Thread.isMainThread {
            updateBlock()
        } else {
            DispatchQueue.main.async(execute: updateBlock)
        }
        return accepted
    }
}

/// Uploaded 3D `.cube` LUT texture for display-only preview monitoring.
struct ActivePreviewLUT {
    let id: UUID
    let texture: MTLTexture
    let size: Int
    let domainMin: SIMD3<Float>
    let domainMax: SIMD3<Float>
    let inputIs709: Bool
}

/// MTKView wrapper — aspect-fits log texture into landscape drawable (no stretch / fake 9:16)
struct CameraPreviewView: UIViewRepresentable {
    let metalPipeline: MetalPipeline
    let previewFeed: PreviewFeed
    @Binding var showClipping: Bool
    @Binding var showFocusPeaking: Bool
    var showDisplayLUT: Bool = false
    var previewLUT: ActivePreviewLUT? = nil
    var lutIntensity: Float = 1.0
    var overlayOnly: Bool = false
    var falseColor: Bool = false
    var zebraThreshold: Int = 100
    var peakingColor: String = "Green"
    var peakingSensitivity: String = "Medium"
    var focusMagnification: Bool = false
    var onFocusHold: ((CGPoint) -> Void)?

    func makeUIView(context: Context) -> MTKView {
        let mtkView = MTKView(frame: .zero, device: metalPipeline.device)
        mtkView.delegate = context.coordinator
        let hold = UILongPressGestureRecognizer(target: context.coordinator,
                                                action: #selector(Coordinator.focusHeld(_:)))
        hold.minimumPressDuration = 0.4
        hold.allowableMovement = 14
        hold.isEnabled = onFocusHold != nil
        mtkView.addGestureRecognizer(hold)
        context.coordinator.focusHold = hold
        mtkView.framebufferOnly = true
        mtkView.colorPixelFormat = .bgra8Unorm
        // Drive rendering directly from incoming processed frames (setNeedsDisplay)
        // rather than an unsynchronized 30Hz timer, eliminating 3:2 pulldown judder.
        mtkView.enableSetNeedsDisplay = true
        mtkView.isPaused = true
        mtkView.autoResizeDrawable = true
        mtkView.clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: overlayOnly ? 0 : 1)
        mtkView.backgroundColor = overlayOnly ? .clear : .black
        mtkView.isOpaque = !overlayOnly
        mtkView.layer.isOpaque = !overlayOnly
        (mtkView.layer as? CAMetalLayer)?.isOpaque = !overlayOnly
        mtkView.contentMode = .scaleToFill
        // Avoid UIKit transforming layers into portrait letterbox mid-record
        mtkView.autoresizingMask = [.flexibleWidth, .flexibleHeight]

        // Triple-buffering & timeout prevents CAMetalLayer from blocking the main thread during VSync transitions
        if let metalLayer = mtkView.layer as? CAMetalLayer {
            metalLayer.maximumDrawableCount = 3
            metalLayer.allowsNextDrawableTimeout = true
            metalLayer.presentsWithTransaction = false
        }

        previewFeed.register(view: mtkView, coordinator: context.coordinator)
        return mtkView
    }

    static func dismantleUIView(_ uiView: MTKView, coordinator: Coordinator) {
        coordinator.previewFeed?.unregister(view: uiView)
    }
 
    func updateUIView(_ uiView: MTKView, context: Context) {
        if context.coordinator.previewFeed !== previewFeed {
            context.coordinator.previewFeed?.unregister(view: uiView)
            context.coordinator.previewFeed = previewFeed
            previewFeed.register(view: uiView, coordinator: context.coordinator)
        }
        let coordinator = context.coordinator
        coordinator.onFocusHold = onFocusHold
        coordinator.focusHold?.isEnabled = onFocusHold != nil
        let settings = RenderSettings(
            showClipping: showClipping,
            showFocusPeaking: showFocusPeaking,
            showDisplayLUT: showDisplayLUT,
            overlayOnly: overlayOnly,
            falseColor: falseColor,
            zebraThreshold: Float(max(0, min(100, zebraThreshold))) / 100,
            peakingColor: ["Red": 1, "White": 2, "Yellow": 3][peakingColor] ?? 0,
            peakingSensitivity: ["Low": 0, "High": 2][peakingSensitivity] ?? 1,
            magnification: focusMagnification ? 2 : 1,
            lutID: previewLUT?.id,
            lutIntensity: max(0, min(1, lutIntensity)),
            lutInputIs709: previewLUT?.inputIs709 ?? false
        )
        let active = UIApplication.shared.applicationState == .active
        let needsRedraw = coordinator.settings != settings || coordinator.isAppActive != active
        if coordinator.settings.overlayOnly != overlayOnly {
            uiView.clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: overlayOnly ? 0 : 1)
            uiView.backgroundColor = overlayOnly ? .clear : .black
            uiView.isOpaque = !overlayOnly
            uiView.layer.isOpaque = !overlayOnly
            (uiView.layer as? CAMetalLayer)?.isOpaque = !overlayOnly
        }
        coordinator.currentLUT = previewLUT
        coordinator.settings = settings
        coordinator.isAppActive = active
        // SwiftUI also updates this representable for unrelated HUD telemetry.
        // Those updates must not redraw the last camera frame.
        if needsRedraw {
            coordinator.invalidateDraw()
            if active { uiView.setNeedsDisplay() }
        }
    }
 
    func makeCoordinator() -> Coordinator {
        let coord = Coordinator(metalPipeline: metalPipeline)
        coord.previewFeed = previewFeed
        return coord
    }
 
    struct RenderSettings: Equatable {
        var showClipping = false
        var showFocusPeaking = false
        var showDisplayLUT = false
        var overlayOnly = false
        var falseColor = false
        var zebraThreshold: Float = 1
        var peakingColor: Int32 = 0
        var peakingSensitivity: Int32 = 1
        var magnification: Float = 1
        var lutID: UUID? = nil
        var lutIntensity: Float = 1
        var lutInputIs709 = false
    }

    // Only a new frame, actual monitoring settings, drawable resize or
    // orientation change can invalidate a completed draw.
    struct DrawSignature: Equatable {
        let frameRevision: UInt64
        let settings: RenderSettings
        let drawableSize: CGSize
        let interfaceFlipped: Bool
    }

    struct DisplayUniforms {
        var destOffset: SIMD2<Int32>
        var destSize: SIMD2<Int32>
        var showClipping: Int32
        var showFocusPeaking: Int32
        var overlayOnly: Int32
        var showDisplayLUT: Int32
        var curveType: Int32
        var flip180: Int32
        var zebraThreshold: Float = 1
        var peakingColor: Int32 = 0
        var peakingSensitivity: Int32 = 1
        var falseColor: Int32 = 0
        var magnification: Float = 1
        var lutSize: Int32 = 0
        var lutIntensity: Float = 0
        var lutHasCustom: Int32 = 0
        var lutPadding0: Int32 = 0
        var lutPadding1: Int32 = 0
        var lutDomainMin: SIMD4<Float> = SIMD4(0, 0, 0, 0)
        var lutDomainMax: SIMD4<Float> = SIMD4(1, 1, 1, 1)
    }

    final class Coordinator: NSObject, MTKViewDelegate {
        let metalPipeline: MetalPipeline
        weak var focusHold: UILongPressGestureRecognizer?
        var onFocusHold: ((CGPoint) -> Void)?

        @MainActor @objc func focusHeld(_ gesture: UILongPressGestureRecognizer) {
            guard gesture.state == .began, gesture.numberOfTouches == 1, let view = gesture.view else { return }
            onFocusHold?(gesture.location(in: view))
        }

        weak var previewFeed: PreviewFeed?
        var currentFrame: PreviewFeed.Frame? {
            didSet {
                if oldValue?.log !== currentFrame?.log ||
                    oldValue?.flipped180 != currentFrame?.flipped180 {
                    frameRevision &+= 1
                }
            }
        }
        private var frameRevision: UInt64 = 0
        private var lastDraw: DrawSignature?
        var settings = RenderSettings()
        var currentLUT: ActivePreviewLUT?
        private let lutPlaceholder: MTLTexture?
        var isAppActive = true

        func invalidateDraw() { lastDraw = nil }

        private let renderCommandQueue: MTLCommandQueue?
        private let renderPipeline: MTLRenderPipelineState?
 
        init(metalPipeline: MetalPipeline) {
            self.metalPipeline = metalPipeline
            self.renderCommandQueue = metalPipeline.device.makeCommandQueue()
            self.lutPlaceholder = CubeLUT.makePlaceholderTexture(device: metalPipeline.device)
            
            let library = metalPipeline.device.makeDefaultLibrary()
            if let vertexFunc = library?.makeFunction(name: "fullscreenVertex"),
               let fragmentFunc = library?.makeFunction(name: "displayFragment") {
                let descriptor = MTLRenderPipelineDescriptor()
                descriptor.vertexFunction = vertexFunc
                descriptor.fragmentFunction = fragmentFunc
                descriptor.colorAttachments[0].pixelFormat = .bgra8Unorm
                self.renderPipeline = try? metalPipeline.device.makeRenderPipelineState(descriptor: descriptor)
            } else {
                self.renderPipeline = nil
            }
        }
 
        func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) {
            invalidateDraw()
            view.setNeedsDisplay()
        }
 
        func draw(in view: MTKView) {
            // Skip duplicate submissions BEFORE acquiring a drawable or
            // allocating a command buffer. Keep lifecycle/resize invalidation.
            guard isAppActive, UIApplication.shared.applicationState == .active else { return }
            let size = view.drawableSize
            guard size.width > 0, size.height > 0 else { return }
            let interfaceFlipped = view.window?.windowScene?.effectiveGeometry.interfaceOrientation == .landscapeLeft
            let transparentOnly = settings.overlayOnly && !settings.showClipping && !settings.showFocusPeaking && !settings.falseColor && settings.magnification == 1
            // A transparent clear has no frame-dependent pixels. Keep the same
            // signature as frames arrive, while retaining resize/settings invalidation.
            let signature = DrawSignature(frameRevision: transparentOnly ? 0 : frameRevision, settings: settings,
                                          drawableSize: size, interfaceFlipped: interfaceFlipped)
            guard signature != lastDraw else { return }

            // When settings.overlayOnly is true (hardware Rec.709 preview is active) and no overlays are requested,
            // skip sampling and clear only when the visible result changes.
            if transparentOnly {
                if let drawable = view.currentDrawable,
                   let commandBuffer = renderCommandQueue?.makeCommandBuffer() {
                    if let renderPassDescriptor = view.currentRenderPassDescriptor,
                       let renderEncoder = commandBuffer.makeRenderCommandEncoder(descriptor: renderPassDescriptor) {
                        renderEncoder.endEncoding()
                        commandBuffer.present(drawable)
                        commandBuffer.commit()
                        lastDraw = signature
                    }
                }
                return
            }

            guard let drawable = view.currentDrawable,
                  let commandBuffer = renderCommandQueue?.makeCommandBuffer() else {
                return
            }
 
            let dest = drawable.texture
            let destW = dest.width
            let destH = dest.height
 
            guard let frame = currentFrame, destW > 0, destH > 0 else {
                if let renderPassDescriptor = view.currentRenderPassDescriptor,
                   let renderEncoder = commandBuffer.makeRenderCommandEncoder(descriptor: renderPassDescriptor) {
                    renderEncoder.endEncoding()
                    commandBuffer.present(drawable)
                    commandBuffer.commit()
                    lastDraw = signature
                }
                return
            }
            let texture = frame.log.texture
 
            let srcW = CGFloat(texture.width)
            let srcH = CGFloat(texture.height)
            let dstW = CGFloat(destW)
            let dstH = CGFloat(destH)
            guard srcW > 0, srcH > 0 else {
                if let renderPassDescriptor = view.currentRenderPassDescriptor,
                   let renderEncoder = commandBuffer.makeRenderCommandEncoder(descriptor: renderPassDescriptor) {
                    renderEncoder.endEncoding()
                    commandBuffer.present(drawable)
                    commandBuffer.commit()
                    lastDraw = signature
                }
                return
            }
 
            // Aspect-fit size inside drawable
            let srcAspect = srcW / srcH
            let dstAspect = dstW / dstH
            var fitW: Int
            var fitH: Int
            if srcAspect > dstAspect {
                fitW = destW
                fitH = max(1, Int((dstW / srcAspect).rounded()))
            } else {
                fitH = destH
                fitW = max(1, Int((dstH * srcAspect).rounded()))
            }
            fitW = min(fitW, destW)
            fitH = min(fitH, destH)
 
            let originX = (destW - fitW) / 2
            let originY = (destH - fitH) / 2
            
            if let renderPassDescriptor = view.currentRenderPassDescriptor,
               let renderPipeline = renderPipeline {
                // fullscreenVertex & displayFragment write 100% of the viewport (including letterbox/pillarbox margins),
                // so loadAction = .dontCare avoids an unnecessary tile clear pass.
                renderPassDescriptor.colorAttachments[0].loadAction = .dontCare
                guard let renderEncoder = commandBuffer.makeRenderCommandEncoder(descriptor: renderPassDescriptor) else {
                    return
                }
                
                let activeLUT = settings.showDisplayLUT && settings.lutID != nil ? currentLUT : nil
                let useCustomLUT = activeLUT != nil
                let runRec709 = settings.showDisplayLUT && (!useCustomLUT || activeLUT!.inputIs709)

                renderEncoder.setRenderPipelineState(renderPipeline)
                renderEncoder.setFragmentTexture(texture, index: 0)
                if let lutTex = activeLUT?.texture ?? lutPlaceholder {
                    renderEncoder.setFragmentTexture(lutTex, index: 1)
                }

                var uniforms = DisplayUniforms(
                    destOffset: SIMD2<Int32>(Int32(originX), Int32(originY)),
                    destSize: SIMD2<Int32>(Int32(fitW), Int32(fitH)),
                    showClipping: settings.showClipping ? 1 : 0,
                    showFocusPeaking: settings.showFocusPeaking ? 1 : 0,
                    overlayOnly: settings.overlayOnly && !settings.falseColor && settings.magnification == 1 ? 1 : 0,
                    showDisplayLUT: runRec709 ? 1 : 0,
                    curveType: Int32(frame.log.curve.rawValue),
                    flip180: interfaceFlipped != frame.flipped180 ? 1 : 0,
                    zebraThreshold: settings.zebraThreshold,
                    peakingColor: settings.peakingColor,
                    peakingSensitivity: settings.peakingSensitivity,
                    falseColor: settings.falseColor ? 1 : 0,
                    magnification: settings.magnification,
                    lutSize: Int32(activeLUT?.size ?? 0),
                    lutIntensity: useCustomLUT ? settings.lutIntensity : 0,
                    lutHasCustom: useCustomLUT ? 1 : 0,
                    lutPadding0: 0,
                    lutPadding1: 0,
                    lutDomainMin: activeLUT.map { SIMD4<Float>($0.domainMin.x, $0.domainMin.y, $0.domainMin.z, 0) } ?? SIMD4(0, 0, 0, 0),
                    lutDomainMax: activeLUT.map { SIMD4<Float>($0.domainMax.x, $0.domainMax.y, $0.domainMax.z, 1) } ?? SIMD4(1, 1, 1, 1)
                )
                renderEncoder.setFragmentBytes(&uniforms, length: MemoryLayout<DisplayUniforms>.stride, index: 0)
                
                // Draw full-screen triangle
                renderEncoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
                renderEncoder.endEncoding()
                commandBuffer.addCompletedHandler { [log = frame.log, lutTex = activeLUT?.texture] _ in
                    withExtendedLifetime((log, lutTex)) {}
                }
                commandBuffer.present(drawable)
                commandBuffer.commit()
                lastDraw = signature
            }
        }
    }
}
