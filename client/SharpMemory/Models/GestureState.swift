//
//  GestureState.swift
//  SharpMemory
//
//  Shared state for gesture-based model transformation
//

import Foundation
import simd

/// Thread-safe state for gesture-controlled model transformation
final class GestureState: @unchecked Sendable {
    private let lock = NSLock()

    // Model transform properties
    private var _rotation: simd_quatf = simd_quatf(angle: 0, axis: SIMD3<Float>(0, 1, 0))
    private var _scale: Float = 1.0
    private var _translation: SIMD3<Float> = SIMD3<Float>(0, 0, -1.5)

    // Two-hand gesture tracking
    private var _isTwoHandActive: Bool = false
    private var _lastMidpoint: SIMD3<Float>? = nil
    private var _lastDistance: Float = 0
    private var _lastHandDirection: SIMD2<Float>? = nil  // XZ plane direction between hands

    // MARK: - Public Properties

    var rotation: simd_quatf {
        get { lock.withLock { _rotation } }
        set { lock.withLock { _rotation = newValue } }
    }

    var scale: Float {
        get { lock.withLock { _scale } }
        set { lock.withLock { _scale = max(0.1, min(5.0, newValue)) } }
    }

    var translation: SIMD3<Float> {
        get { lock.withLock { _translation } }
        set { lock.withLock { _translation = newValue } }
    }

    var isTwoHandActive: Bool {
        get { lock.withLock { _isTwoHandActive } }
        set { lock.withLock { _isTwoHandActive = newValue } }
    }

    // MARK: - Transform Matrix

    /// Returns the combined model transformation matrix
    var modelTransform: simd_float4x4 {
        lock.withLock {
            let scaleMatrix = simd_float4x4(diagonal: SIMD4<Float>(_scale, _scale, _scale, 1))
            let rotationMatrix = simd_float4x4(_rotation)
            let translationMatrix = matrix4x4_translation(_translation.x, _translation.y, _translation.z)

            // Apply: translate -> rotate -> scale
            return translationMatrix * rotationMatrix * scaleMatrix
        }
    }

    // MARK: - Two-Hand Gesture Updates

    /// Process two-hand gesture: scale, rotation, and drag simultaneously.
    /// Returns true if this is a continuation (has previous frame data).
    func updateTwoHand(posA: SIMD3<Float>, posB: SIMD3<Float>) {
        lock.withLock {
            let midpoint = (posA + posB) * 0.5
            let distance = simd_distance(posA, posB)
            // Direction from A to B projected onto XZ plane
            let dirXZ = SIMD2<Float>(posB.x - posA.x, posB.z - posA.z)
            let dirLen = simd_length(dirXZ)

            if _isTwoHandActive, let lastMid = _lastMidpoint, _lastDistance > 0, let lastDir = _lastHandDirection {
                // --- Scale: distance ratio ---
                let scaleFactor = distance / _lastDistance
                _scale = max(0.1, min(5.0, _scale * scaleFactor))

                // --- Rotation: angle change between hand directions on XZ plane ---
                if dirLen > 0.001 {
                    let normDir = dirXZ / dirLen
                    let lastDirLen = simd_length(lastDir)
                    if lastDirLen > 0.001 {
                        let normLastDir = lastDir / lastDirLen
                        // Cross product (2D) gives sin of angle, dot gives cos
                        let cross = normLastDir.x * normDir.y - normLastDir.y * normDir.x
                        let dot = simd_dot(normLastDir, normDir)
                        let rawAngle = atan2(cross, dot)
                        let angle = -rawAngle * 0.3  // Invert direction, reduce sensitivity
                        if abs(angle) > 0.0003 {
                            let yRotation = simd_quatf(angle: angle, axis: SIMD3<Float>(0, 1, 0))
                            _rotation = yRotation * _rotation
                        }
                    }
                }

                // --- Drag: midpoint delta (amplified) ---
                let delta = (midpoint - lastMid) * 3.0
                _translation += delta
            }

            _isTwoHandActive = true
            _lastMidpoint = midpoint
            _lastDistance = distance
            _lastHandDirection = dirLen > 0.001 ? dirXZ : _lastHandDirection
        }
    }

    /// End two-hand gesture tracking
    func endTwoHand() {
        lock.withLock {
            _isTwoHandActive = false
            _lastMidpoint = nil
            _lastDistance = 0
            _lastHandDirection = nil
        }
    }

    /// Reset to default state
    func reset() {
        lock.withLock {
            _rotation = simd_quatf(angle: 0, axis: SIMD3<Float>(0, 1, 0))
            _scale = 1.0
            _translation = SIMD3<Float>(0, 0, -1.5)
            _isTwoHandActive = false
            _lastMidpoint = nil
            _lastDistance = 0
            _lastHandDirection = nil
        }
    }
}
