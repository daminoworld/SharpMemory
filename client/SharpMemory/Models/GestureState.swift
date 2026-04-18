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
    
    // Gesture tracking
    private var _isPinching: Bool = false
    private var _lastPinchDistance: Float = 0
    private var _lastPinchPosition: SIMD3<Float>? = nil
    
    // MARK: - Public Properties
    
    var rotation: simd_quatf {
        get { lock.withLock { _rotation } }
        set { lock.withLock { _rotation = newValue } }
    }
    
    var scale: Float {
        get { lock.withLock { _scale } }
        set { lock.withLock { _scale = max(0.1, min(5.0, newValue)) } } // Clamp between 0.1x and 5x
    }
    
    var translation: SIMD3<Float> {
        get { lock.withLock { _translation } }
        set { lock.withLock { _translation = newValue } }
    }
    
    var isPinching: Bool {
        get { lock.withLock { _isPinching } }
        set { lock.withLock { _isPinching = newValue } }
    }
    
    var lastPinchDistance: Float {
        get { lock.withLock { _lastPinchDistance } }
        set { lock.withLock { _lastPinchDistance = newValue } }
    }
    
    var lastPinchPosition: SIMD3<Float>? {
        get { lock.withLock { _lastPinchPosition } }
        set { lock.withLock { _lastPinchPosition = newValue } }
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
    
    // MARK: - Gesture Updates
    
    /// Apply rotation delta from drag gesture (Y-axis only for horizontal rotation)
    func applyRotation(deltaX: Float) {
        lock.withLock {
            // Horizontal drag -> Y-axis rotation (rotate left/right)
            let yRotation = simd_quatf(angle: deltaX, axis: SIMD3<Float>(0, 1, 0))

            _rotation = yRotation * _rotation
        }
    }
    
    /// Apply scale delta from pinch gesture
    func applyScale(factor: Float) {
        lock.withLock {
            _scale = max(0.1, min(5.0, _scale * factor))
        }
    }
    
    /// Reset to default state
    func reset() {
        lock.withLock {
            _rotation = simd_quatf(angle: 0, axis: SIMD3<Float>(0, 1, 0))
            _scale = 1.0
            _translation = SIMD3<Float>(0, 0, -1.5)
            _isPinching = false
            _lastPinchDistance = 0
            _lastPinchPosition = nil
        }
    }
}
