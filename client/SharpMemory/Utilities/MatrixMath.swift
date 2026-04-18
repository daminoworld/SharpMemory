//
//  MatrixMath.swift
//  SharpMemory
//
//  Matrix transformation helpers for 3D rendering
//

import simd

/// Create a 4x4 translation matrix
nonisolated func matrix4x4_translation(_ x: Float, _ y: Float, _ z: Float) -> simd_float4x4 {
    return simd_float4x4(
        SIMD4<Float>(1, 0, 0, 0),
        SIMD4<Float>(0, 1, 0, 0),
        SIMD4<Float>(0, 0, 1, 0),
        SIMD4<Float>(x, y, z, 1)
    )
}

/// Create a 4x4 rotation matrix around an arbitrary axis
nonisolated func matrix4x4_rotation(radians: Float, axis: SIMD3<Float>) -> simd_float4x4 {
    let normalizedAxis = normalize(axis)
    let x = normalizedAxis.x
    let y = normalizedAxis.y
    let z = normalizedAxis.z

    let c = cos(radians)
    let s = sin(radians)
    let t = 1 - c

    return simd_float4x4(
        SIMD4<Float>(
            t * x * x + c,
            t * x * y + z * s,
            t * x * z - y * s,
            0
        ),
        SIMD4<Float>(
            t * x * y - z * s,
            t * y * y + c,
            t * y * z + x * s,
            0
        ),
        SIMD4<Float>(
            t * x * z + y * s,
            t * y * z - x * s,
            t * z * z + c,
            0
        ),
        SIMD4<Float>(0, 0, 0, 1)
    )
}

/// Create a 4x4 scale matrix
nonisolated func matrix4x4_scale(_ x: Float, _ y: Float, _ z: Float) -> simd_float4x4 {
    return simd_float4x4(
        SIMD4<Float>(x, 0, 0, 0),
        SIMD4<Float>(0, y, 0, 0),
        SIMD4<Float>(0, 0, z, 0),
        SIMD4<Float>(0, 0, 0, 1)
    )
}
