//
//  SharpMemoryApp.swift
//  SharpMemory
//
//  App entry point for SharpMemory
//

import SwiftUI
import CompositorServices

@main
struct SharpMemoryApp: App {

    @State private var appModel = AppModel()

    var body: some Scene {
        WindowGroup {
            ContentView()
                .environment(appModel)
        }

        ImmersiveSpace(for: ModelState.self) { $modelState in
            CompositorLayer(configuration: SplatConfiguration()) { layerRenderer in
                if let modelState = modelState {
                    SplatSceneRenderer.startRendering(layerRenderer, modelState: modelState)
                }
            }
        }
        .immersionStyle(selection: .constant(.mixed), in: .mixed)
     }
}
