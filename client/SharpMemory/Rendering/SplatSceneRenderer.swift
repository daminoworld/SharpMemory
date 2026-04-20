//
//  SplatSceneRenderer.swift
//  SharpMemory
//
//  Main renderer for 3D Gaussian Splats using MetalSplatter
//

import CompositorServices
import _CompositorServices_SwiftUI
import SwiftUI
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

    private let modelState: ModelState
    private let gestureState = GestureState()

    // Track active pinch events by input ID
    private var activePinches: [SpatialEventCollection.Event.ID: SIMD3<Float>] = [:]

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
        arSession = ARKitSession()
    }

    // MARK: - Spatial Event Handling (replaces HandTrackingProvider)

    @MainActor
    private func setupSpatialEvents() {
        layerRenderer.onSpatialEvent = { [weak self] events in
            guard let self else { return }
            self.handleSpatialEvents(events)
        }
    }

    private func handleSpatialEvents(_ events: SpatialEventCollection) {
        for event in events {
            switch event.phase {
            case .active:
                // Get pinch position from input device pose
                if let pose = event.inputDevicePose {
                    let position = SIMD3<Float>(
                        Float(pose.pose3D.position.x),
                        Float(pose.pose3D.position.y),
                        Float(pose.pose3D.position.z)
                    )
                    activePinches[event.id] = position
                }

            case .ended, .cancelled:
                activePinches.removeValue(forKey: event.id)
                // Reset gesture tracking when all pinches end
                if activePinches.isEmpty {
                    gestureState.isPinching = false
                    gestureState.lastPinchDistance = 0
                    gestureState.lastPinchPosition = nil
                }

            default:
                break
            }
        }

        // Process gestures based on active pinch count
        let positions = Array(activePinches.values)

        if positions.count >= 2 {
            // Two-hand pinch: scale
            let distance = simd_distance(positions[0], positions[1])

            if gestureState.lastPinchDistance > 0 {
                let scaleFactor = distance / gestureState.lastPinchDistance
                gestureState.applyScale(factor: scaleFactor)
            }
            gestureState.lastPinchDistance = distance
            gestureState.isPinching = true
            gestureState.lastPinchPosition = nil

        } else if positions.count == 1 {
            // Single-hand pinch: rotation
            let position = positions[0]

            if let lastPos = gestureState.lastPinchPosition {
                let delta = position - lastPos
                // Horizontal movement -> Y-axis rotation
                let rotationAngle = delta.x * 5.0
                gestureState.applyRotation(deltaX: rotationAngle)
            }
            gestureState.lastPinchPosition = position
            gestureState.isPinching = true
            gestureState.lastPinchDistance = 0

        } else {
            gestureState.isPinching = false
            gestureState.lastPinchDistance = 0
            gestureState.lastPinchPosition = nil
        }
    }

    /// Static entry point for starting the renderer
    static func startRendering(_ layerRenderer: LayerRenderer, modelState: ModelState) {
        let renderer = SplatSceneRenderer(layerRenderer, modelState: modelState)
        Task { @MainActor in
            renderer.setupSpatialEvents()
        }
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
        let splat = try SplatRenderer(
            device: device,
            colorFormat: layerRenderer.configuration.colorFormat,
            depthFormat: layerRenderer.configuration.depthFormat,
            sampleCount: 1,
            maxViewCount: layerRenderer.properties.viewCount,
            maxSimultaneousRenders: 3
        )

        // Load PLY via SplatIO and create a chunk with pre-sized GPU buffers.
        var points = try await AutodetectSceneReader(modelState.plyFileURL).readAll()

        // Scale-based pruning: remove the smallest splats that contribute least visually.
        // Sort by volume (product of linear scales), remove the smallest to hit target count.
        let maxSplatCount = 500_000
        let beforeCount = points.count
        if points.count > maxSplatCount {
            // Compute volume for each splat and find the threshold
            var volumes = points.map { point -> Float in
                let s = point.scale.asLinearFloat
                return s.x * s.y * s.z
            }
            // Find the volume threshold: we want to keep the largest maxSplatCount splats
            volumes.sort()
            let threshold = volumes[points.count - maxSplatCount]
            points.removeAll { point in
                let s = point.scale.asLinearFloat
                return s.x * s.y * s.z < threshold
            }
        }
        Self.log.info("Scale pruning: \(beforeCount) → \(points.count) (\(beforeCount - points.count) removed)")

        let chunk = try SplatChunk(device: device, from: points)
        await splat.addChunk(chunk)

        self.splatRenderer = splat

        // Log sort times for performance monitoring
        splat.onSortComplete = { (duration: TimeInterval, visibleCount: Int, totalCount: Int) in
            let ms = duration * 1000
            let culledPercent = totalCount > 0 ? Int(100.0 * Double(totalCount - visibleCount) / Double(totalCount)) : 0
            if ms > 50 {
                Self.log.warning("⚠️ Sort took \(String(format: "%.1f", ms))ms (target: <50ms) — visible: \(visibleCount)/\(totalCount) (\(culledPercent)% culled)")
            } else {
                Self.log.info("✅ Sort completed in \(String(format: "%.1f", ms))ms — visible: \(visibleCount)/\(totalCount) (\(culledPercent)% culled)")
            }
        }

        Self.log.info("PLY file loaded successfully. Splat count: \(splat.splatCount)")
    }

    func startRenderLoop() {
        Task(executorPreference: RendererTaskExecutor.shared) {
            // Start ARSession with world tracking only (no HandTrackingProvider)
            do {
                try await self.arSession.run([self.worldTracking])
                Self.log.info("ARSession started with world tracking only")
            } catch {
                Self.log.error("Failed to initialize ARSession: \(error.localizedDescription)")
            }

            // Wait for world tracking to be fully running before starting render loop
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
                    return
                } else {
                    renderFrame()
                }
            }
            if layerRenderer.state == .invalidated {
                return
            }
        }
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

        frame.startSubmission()

        // Use first drawable for timing/anchor calculations
        let primaryDrawable = drawables[0]
        let time = LayerRenderer.Clock.Instant.epoch
            .duration(to: primaryDrawable.frameTiming.presentationTime).timeInterval

        let deviceAnchor = worldTracking.queryDeviceAnchor(atTimestamp: time)

        let renderStartTime = CACurrentMediaTime()
        var anyDidRender = false

        for (index, drawable) in drawables.enumerated() {
            guard let commandBuffer = commandQueue.makeCommandBuffer() else {
                Self.log.error("Failed to create command buffer")
                continue
            }

            drawable.deviceAnchor = deviceAnchor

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

            // Always present the drawable — compositor requires encodePresent
            // on every drawable before endSubmission, even if render was skipped.
            drawable.encodePresent(commandBuffer: commandBuffer)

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
