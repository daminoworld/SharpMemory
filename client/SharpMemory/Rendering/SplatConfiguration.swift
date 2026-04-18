//
//  SplatConfiguration.swift
//  SharpMemory
//
//  CompositorLayer configuration for optimal rendering
//

#if os(visionOS)
import CompositorServices
import SwiftUI

/// Configuration for CompositorLayer rendering
struct SplatConfiguration: CompositorLayerConfiguration {
    func makeConfiguration(
        capabilities: LayerRenderer.Capabilities,
        configuration: inout LayerRenderer.Configuration
    ) {
        // Use 32-bit float depth for high quality reprojection
        configuration.depthFormat = .depth32Float

        // Use standard 8-bit sRGB color
        configuration.colorFormat = .bgra8Unorm_srgb

        // Enable foveated rendering if supported (Vision Pro)
        configuration.isFoveationEnabled = capabilities.supportsFoveation

        // Determine layout based on foveation support
        let options: LayerRenderer.Capabilities.SupportedLayoutsOptions =
            configuration.isFoveationEnabled ? [.foveationEnabled] : []
        let supportedLayouts = capabilities.supportedLayouts(options: options)

        // Prefer layered rendering for stereo (more efficient)
        configuration.layout = supportedLayouts.contains(.layered) ? .layered : .dedicated
    }
}
#endif
