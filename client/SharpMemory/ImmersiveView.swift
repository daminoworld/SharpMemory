//
//  ImmersiveView.swift
//  SharpMemory
//
//  Immersive view for rendering 3D Gaussian Splats
//

import SwiftUI
import CompositorServices

struct ImmersiveView: ImmersiveSpaceContent {
    let modelState: ModelState

    var body: some ImmersiveSpaceContent {
        CompositorLayer(configuration: SplatConfiguration()) { layerRenderer in
            SplatSceneRenderer.startRendering(layerRenderer, modelState: modelState)
        }
    }
}

//#Preview(immersionStyle: .mixed) {
//    // Preview requires a mock ModelState
//    let mockURL = URL(fileURLWithPath: "/tmp/preview.ply")
//    let mockState = ModelState(
//        plyFileURL: mockURL,
//        photoIdentifier: "preview",
//        fileSize: 1024
//    )
//    return ImmersiveView(modelState: mockState)
//        .environment(AppModel())
//}
