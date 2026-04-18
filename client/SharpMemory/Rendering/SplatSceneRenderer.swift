//
//  SplatSceneRenderer.swift
//  SharpMemory
//
//  Main renderer for 3D Gaussian Splats using MetalSplatter
//

import CompositorServices
import Metal
import MetalSplatter
import SplatIO
import ARKit
import os
import simd

extension LayerRenderer.Clock.Instant.Duration {
    nonisolated var timeInterval: TimeInterval {
        let nanoseconds = TimeInterval(components.attoseconds / 1_000_000_000)
        return TimeInterval(components.seconds) + (nanoseconds / TimeInterval(NSEC_PER_SEC))
    }
}

/// Manages rendering for visionOS immersive spaces
nonisolated final class SplatSceneRenderer: @unchecked Sendable {
    private static let log = Logger(
        subsystem: Bundle.main.bundleIdentifier ?? "SharpMemory",
        category: "SplatSceneRenderer"
    )

    let layerRenderer: LayerRenderer
    let device: MTLDevice
    let commandQueue: MTLCommandQueue

    private var splatRenderer: SplatRenderer?
    private let inFlightSemaphore = DispatchSemaphore(value: 3)

    let arSession: ARKitSession
    let worldTracking: WorldTrackingProvider
    let handTracking: HandTrackingProvider?

    private let modelState: ModelState
    private let gestureState = GestureState()
    
    // Pinch detection thresholds
    private let pinchThreshold: Float = 0.035 // 3.5cm between thumb and index = pinching (more reliable)
    
    // Track if we've had at least one successful render
    // Before first success: always present (to show loading)
    // After first success: only present when render succeeds (to prevent flickering)
    private var hasRenderedSuccessfully = false
    


    // Performance monitoring
    private var lastFrameTime: CFTimeInterval = 0
    private var frameCount: Int = 0
    private var skippedFrameCount: Int = 0

    init(_ layerRenderer: LayerRenderer, modelState: ModelState) {
        self.layerRenderer = layerRenderer
        self.device = layerRenderer.device
        self.commandQueue = device.makeCommandQueue()!
        self.modelState = modelState

        worldTracking = WorldTrackingProvider()
        // Only initialize hand tracking if supported on this device
        handTracking = HandTrackingProvider.isSupported ? HandTrackingProvider() : nil
        arSession = ARKitSession()
    }

    /// Static entry point for starting the renderer
    static func startRendering(_ layerRenderer: LayerRenderer, modelState: ModelState) {
        let renderer = SplatSceneRenderer(layerRenderer, modelState: modelState)
        Task {
            do {
                try await renderer.load()
                renderer.startRenderLoop()
            } catch {
                log.error("Error loading model: \(error.localizedDescription)")
            }
        }
    }

    func load() async throws {
        Self.log.info("Loading PLY file: \(self.modelState.plyFileURL.path)")

        // Initialize SplatRenderer
        // highQualityDepth: false reduces GPU load ~5% (scier recommendation, Issue #54)
        let splat = try SplatRenderer(
            device: device,
            colorFormat: layerRenderer.configuration.colorFormat,
            depthFormat: layerRenderer.configuration.depthFormat,
            sampleCount: 1,
            maxViewCount: layerRenderer.properties.viewCount,
            maxSimultaneousRenders: 3,
            highQualityDepth: false
        )

        // Load PLY via SplatIO and create a chunk with pre-sized GPU buffers.
        // This avoids repeated Metal buffer reallocations during load.
        let points = try await AutodetectSceneReader(modelState.plyFileURL).readAll()
        let chunk = try SplatChunk(device: device, from: points)
        await splat.addChunk(chunk)

        self.splatRenderer = splat
        
        // Log sort times for performance monitoring
        splat.onSortComplete = { (duration: TimeInterval) in
            let ms = duration * 1000
            if ms > 50 {
                Self.log.warning("⚠️ Sort took \(String(format: "%.1f", ms))ms (target: <50ms)")
            } else {
                Self.log.info("✅ Sort completed in \(String(format: "%.1f", ms))ms")
            }
        }
        
        Self.log.info("PLY file loaded successfully. Splat count: \(splat.splatCount)")
    }

    func startRenderLoop() {
        Task(executorPreference: RendererTaskExecutor.shared) {
            // Start ARSession with available providers
            do {
                if let handTracking = self.handTracking {
                    try await self.arSession.run([self.worldTracking, handTracking])
                    Self.log.info("ARSession started with world and hand tracking")
                } else {
                    try await self.arSession.run([self.worldTracking])
                    Self.log.info("ARSession started with world tracking only (hand tracking not supㅁported)")
                }
            } catch {
                Self.log.error("Failed to initialize ARSession: \(error.localizedDescription)")
                // Try world tracking only as fallback
                do {
                    try await self.arSession.run([self.worldTracking])
                    Self.log.warning("ARSession started with world tracking only (fallback)")
                } catch {
                    Self.log.error("Failed to initialize ARSession completely: \(error.localizedDescription)")
                    // Continue anyway - rendering might still work without tracking
                }
            }

            // Wait for world tracking to be fully running before starting render loop
            // This prevents "device_anchor can only be queried when provider is running" errors
            var waitAttempts = 0
            while self.worldTracking.state != .running && waitAttempts < 50 {
                try? await Task.sleep(nanoseconds: 20_000_000)  // 20ms per attempt, max 1 second
                waitAttempts += 1
            }
            
            if self.worldTracking.state == .running {
                Self.log.info("World tracking confirmed running, starting render loop")
            } else {
                Self.log.warning("World tracking not running after wait, starting render loop anyway")
            }
            
            self.renderLoop()
        }
    }

    private func renderLoop() {
        while true {
            autoreleasepool {
                if layerRenderer.state == .invalidated {
                    Self.log.warning("Layer is invalidated")
                    return
                } else if layerRenderer.state == .paused {
                    layerRenderer.waitUntilRunning()
                } else {
                    updateGestures()
                    renderFrame()
                }
            }
            if layerRenderer.state == .invalidated {
                return
            }
        }
    }
    
    // MARK: - Gesture Detection
    
    private func updateGestures() {
        // Skip if hand tracking is not available or not running
        guard let handTracking = handTracking, handTracking.state == .running else { return }
        
        // Get latest hand anchors
        let leftHand = handTracking.latestAnchors.leftHand
        let rightHand = handTracking.latestAnchors.rightHand
        
        // Get pinch info for each hand
        let leftPinch = getPinchInfo(hand: leftHand)
        let rightPinch = getPinchInfo(hand: rightHand)
        
        // Two-hand pinch for scaling
        if let leftPos = leftPinch?.position, let rightPos = rightPinch?.position,
           leftPinch?.isPinching == true, rightPinch?.isPinching == true {
            let currentDistance = simd_distance(leftPos, rightPos)
            
            if gestureState.lastPinchDistance > 0 {
                let scaleFactor = currentDistance / gestureState.lastPinchDistance
                gestureState.applyScale(factor: scaleFactor)
            }
            gestureState.lastPinchDistance = currentDistance
            gestureState.isPinching = true
            gestureState.lastPinchPosition = nil // Clear single-hand tracking
        }
        // Single-hand pinch for rotation (Y-axis only)
        // Prioritize the hand that is actually pinching
        else if let activePinch = [leftPinch, rightPinch].compactMap({ $0 }).first(where: { $0.isPinching }) {
            if let lastPos = gestureState.lastPinchPosition {
                let delta = activePinch.position - lastPos
                // Only horizontal movement (X) -> Y-axis rotation (rotate left/right)
                // Sensitivity: 5.0 = moderate rotation speed
                let rotationAngle = delta.x * 5.0
                gestureState.applyRotation(deltaX: rotationAngle)
            }
            gestureState.lastPinchPosition = activePinch.position
            gestureState.isPinching = true
            gestureState.lastPinchDistance = 0
        }
        // No pinch - reset tracking
        else {
            gestureState.isPinching = false
            gestureState.lastPinchDistance = 0
            gestureState.lastPinchPosition = nil
        }
    }
    
    private struct PinchInfo {
        let isPinching: Bool
        let position: SIMD3<Float> // Midpoint between thumb and index
    }
    
    private func getPinchInfo(hand: HandAnchor?) -> PinchInfo? {
        guard let hand = hand, hand.isTracked else { return nil }
        
        let skeleton = hand.handSkeleton
        guard let thumbTip = skeleton?.joint(.thumbTip),
              let indexTip = skeleton?.joint(.indexFingerTip),
              thumbTip.isTracked, indexTip.isTracked else {
            return nil
        }
        
        // Get positions in world space
        let thumbPos = hand.originFromAnchorTransform * thumbTip.anchorFromJointTransform
        let indexPos = hand.originFromAnchorTransform * indexTip.anchorFromJointTransform
        
        let thumbPosition = SIMD3<Float>(thumbPos.columns.3.x, thumbPos.columns.3.y, thumbPos.columns.3.z)
        let indexPosition = SIMD3<Float>(indexPos.columns.3.x, indexPos.columns.3.y, indexPos.columns.3.z)
        
        let distance = simd_distance(thumbPosition, indexPosition)
        let midpoint = (thumbPosition + indexPosition) / 2
        
        return PinchInfo(
            isPinching: distance < pinchThreshold,
            position: midpoint
        )
    }

    private func renderFrame() {
        guard let frame = layerRenderer.queryNextFrame() else { return }

        frame.startUpdate()
        frame.endUpdate()

        guard let timing = frame.predictTiming() else { return }
        LayerRenderer.Clock().wait(until: timing.optimalInputTime)

        let drawables = frame.queryDrawables()
        guard !drawables.isEmpty else { return }

        guard let splatRenderer, splatRenderer.splatCount > 0 else { return }

        _ = inFlightSemaphore.wait(timeout: .distantFuture)

        // Match upstream: startSubmission immediately after semaphore, before anchor query
        frame.startSubmission()

        // Use first drawable for timing/anchor calculations
        let primaryDrawable = drawables[0]
        let time = LayerRenderer.Clock.Instant.epoch
            .duration(to: primaryDrawable.frameTiming.presentationTime).timeInterval

        // Match upstream: query anchor directly, let it be nil if unavailable
        let deviceAnchor = worldTracking.queryDeviceAnchor(atTimestamp: time)

        let renderStartTime = CACurrentMediaTime()
        var anyDidRender = false

        for (index, drawable) in drawables.enumerated() {
            guard let commandBuffer = commandQueue.makeCommandBuffer() else {
                Self.log.error("Failed to create command buffer")
                continue
            }

            drawable.deviceAnchor = deviceAnchor

            // Match upstream: signal semaphore on last drawable only
            if index == drawables.count - 1 {
                let semaphore = inFlightSemaphore
                commandBuffer.addCompletedHandler { _ in
                    semaphore.signal()
                }
            }

            let viewports = self.viewportDescriptors(drawable: drawable, deviceAnchor: deviceAnchor)

            let didRender: Bool
            do {
                didRender = try splatRenderer.render(
                    viewports: viewports,
                    colorTexture: drawable.colorTextures[0],
                    colorStoreAction: .store,
                    depthTexture: drawable.depthTextures[0],
                    rasterizationRateMap: drawable.rasterizationRateMaps.first,
                    renderTargetArrayLength: layerRenderer.configuration.layout == .layered ? drawable.views.count : 1,
                    to: commandBuffer
                )
            } catch {
                Self.log.error("Render error: \(error.localizedDescription)")
                didRender = false
            }

            if didRender {
                anyDidRender = true
            }

            // Match upstream: only present when render succeeded
            if didRender {
                drawable.encodePresent(commandBuffer: commandBuffer)
            }

            commandBuffer.commit()
        }

        let renderTime = (CACurrentMediaTime() - renderStartTime) * 1000

        // Performance monitoring
        frameCount += 1
        if !anyDidRender { skippedFrameCount += 1 }

        let currentTime = CACurrentMediaTime()
        let fps = lastFrameTime > 0 ? 1.0 / (currentTime - lastFrameTime) : 0
        lastFrameTime = currentTime

        if frameCount % 60 == 0 {
            Self.log.info("""
                📊 Performance (last 60 frames):
                - FPS: \(String(format: "%.1f", fps))
                - Frames Skipped: \(self.skippedFrameCount)
                - Splat Count: \(splatRenderer.splatCount)
                - High Quality Depth: \(splatRenderer.highQualityDepth)
            """)
            skippedFrameCount = 0
        }

        if !anyDidRender {
            Self.log.warning("❌ Frame SKIPPED: \(String(format: "%.1f", renderTime))ms")
        } else {
            hasRenderedSuccessfully = true
        }

        frame.endSubmission()
    }

    private func viewportDescriptors(drawable: LayerRenderer.Drawable, deviceAnchor: DeviceAnchor?) -> [SplatRenderer.ViewportDescriptor] {
        // Base rotation to orient model correctly (face towards camera)
        let commonUpCalibration = matrix4x4_rotation(radians: .pi, axis: SIMD3<Float>(0, 0, 1))
        
        // Get gesture-controlled transform (includes translation at Z=-1.5, rotation, scale)
        let gestureTransform = gestureState.modelTransform
        
        let simdDeviceAnchor = deviceAnchor?.originFromAnchorTransform ?? matrix_identity_float4x4

        return drawable.views.enumerated().map { (index, view) in
            let userViewpointMatrix = (simdDeviceAnchor * view.transform).inverse
            let projectionMatrix = drawable.computeProjection(viewIndex: index)
            let screenSize = SIMD2(
                x: Int(view.textureMap.viewport.width),
                y: Int(view.textureMap.viewport.height)
            )

            // Calculate final view matrix matching upstream SampleApp exactly.
            // upstream: viewMatrix = userViewpointMatrix * translationMatrix * rotationMatrix * commonUpCalibration
            // us:       viewMatrix = userViewpointMatrix * gestureTransform * commonUpCalibration
            let viewMatrix = userViewpointMatrix * gestureTransform * commonUpCalibration

            return SplatRenderer.ViewportDescriptor(
                viewport: view.textureMap.viewport,
                projectionMatrix: projectionMatrix,
                viewMatrix: viewMatrix,
                screenSize: screenSize
            )
        }
    }
}
