//
//  GalleryView.swift
//  SharpMemory
//
//  Gallery view displaying all cached 3D models in a grid
//

import SwiftUI

/// Gallery view for browsing cached models in a grid layout
struct GalleryView: View {
    @State private var viewModel = GalleryViewModel()
    let on3DView: (ModelState) -> Void
    
    /// External trigger to refresh the gallery (increment to trigger reload)
    var refreshTrigger: Int = 0

    // Grid layout: 3 columns on visionOS
    private let columns = [
        GridItem(.flexible(), spacing: 16),
        GridItem(.flexible(), spacing: 16),
        GridItem(.flexible(), spacing: 16)
    ]

    var body: some View {
        ScrollView {
            if viewModel.isLoading {
                ProgressView("로딩 중...")
                    .padding()
            } else if let error = viewModel.errorMessage {
                VStack(spacing: 12) {
                    Image(systemName: "exclamationmark.triangle")
                        .font(.system(size: 48))
                        .foregroundStyle(.red)
                    Text("오류 발생")
                        .font(.headline)
                    Text(error)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                    Button("다시 시도") {
                        Task {
                            await viewModel.loadCachedModels()
                        }
                    }
                    .buttonStyle(.borderedProminent)
                }
                .padding()
            } else if viewModel.cachedModels.isEmpty {
                ContentUnavailableView(
                    "변환된 3D 메모리가 없습니다",
                    systemImage: "photo.stack",
                    description: Text("사진을 선택하여 3D 메모리를 만들어보세요")
                )
                .padding()
            } else {
                LazyVGrid(columns: columns, spacing: 16) {
                    ForEach(viewModel.cachedModels) { model in
                        GalleryGridItem(
                            model: model,
                            onTap: { on3DView(model) },
                            onDelete: {
                                Task {
                                    await viewModel.deleteModel(model)
                                }
                            }
                        )
                    }
                }
                .padding()
            }
        }
        .task {
            await viewModel.loadCachedModels()
        }
        .onChange(of: refreshTrigger) { _, _ in
            Task {
                await viewModel.loadCachedModels()
            }
        }
    }
}

