//
//  ContentView.swift
//  SharpMemory
//
//  Main UI for selecting photos and viewing processing status
//

import SwiftUI
import PhotosUI
import UniformTypeIdentifiers

struct ContentView: View {
    @State private var viewModel = PhotoProcessingViewModel()
    @State private var selectedItem: PhotosPickerItem?
    @State private var isFileImporterPresented = false
    @State private var isPhotoPickerPresented = false
    @State private var galleryRefreshTrigger = 0
    @Environment(\.openImmersiveSpace) var openImmersiveSpace
    @Environment(\.dismissImmersiveSpace) var dismissImmersiveSpace
    @Environment(AppModel.self) var appModel

    var body: some View {
        ZStack {
            // Main gallery view (always visible)
            VStack(spacing: 0) {
                // Header
                HStack {
                    Text("Sharp Memory")
                        .font(.largeTitle)
                        .bold()

                    Spacer()

                    // Add menu with photo and PLY import options
                    Menu {
                        // Photo picker - converts via server
                        Button {
                            isPhotoPickerPresented = true
                        } label: {
                            Label("사진에서 변환", systemImage: "photo")
                        }
                        
                        // PLY file import - direct load
                        Button {
                            isFileImporterPresented = true
                        } label: {
                            Label("PLY 파일 가져오기", systemImage: "doc.badge.plus")
                        }
                    } label: {
                        Label("추가", systemImage: "plus.circle.fill")
                            .font(.largeTitle)
                            .labelStyle(.iconOnly)
                    }
                    .buttonStyle(.borderless)
                    .disabled(!isIdle)
                    .opacity(isIdle ? 1.0 : 0.5)
                    .photosPicker(isPresented: $isPhotoPickerPresented, selection: $selectedItem, matching: .images)
                    .onChange(of: selectedItem) { oldValue, newValue in
                        Task {
                            await viewModel.processPhoto(newValue)
                            galleryRefreshTrigger += 1
                        }
                    }
                }
                .padding()

                Divider()

                // Gallery (always visible, fills space)
                GalleryView(refreshTrigger: galleryRefreshTrigger) { selectedModel in
                    Task {
                        await openCachedModel(selectedModel)
                    }
                }
            }
            .fileImporter(
                isPresented: $isFileImporterPresented,
                allowedContentTypes: [UTType(filenameExtension: "ply") ?? .data],
                allowsMultipleSelection: false
            ) { result in
                switch result {
                case .success(let urls):
                    if let url = urls.first {
                        Task {
                            await viewModel.importPLYFile(url)
                            // Refresh gallery after import
                            galleryRefreshTrigger += 1
                        }
                    }
                case .failure(let error):
                    viewModel.appState = .error("파일 선택 실패: \(error.localizedDescription)")
                }
            }

            // Processing overlay (shown during non-idle states)
            if !isIdle {
                processingOverlay
            }
        }
    }

    private var isIdle: Bool {
        if case .idle = viewModel.appState {
            return true
        }
        return false
    }

    private var processingOverlay: some View {
        ZStack {
            // Semi-transparent background
            Color.black.opacity(0.7)
                .ignoresSafeArea()

            // Processing state view
            VStack(spacing: 20) {
                switch viewModel.appState {
                case .uploading(let progress):
                    ProgressView(value: progress) {
                        Text("업로드 중...")
                    }
                    .frame(width: 300)

                case .processing(_, let progress):
                    ProgressView(value: progress ?? 0) {
                        Text("변환 중...")
                    }
                    .frame(width: 300)
                    if let progress = progress {
                        Text("\(Int(progress * 100))%")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }

                case .downloading(let progress):
                    ProgressView(value: progress) {
                        Text("다운로드 중...")
                    }
                    .frame(width: 300)

                case .ready(let modelState):
                    VStack(spacing: 20) {
                        Image(systemName: "checkmark.circle.fill")
                            .font(.system(size: 60))
                            .foregroundStyle(.green)

                        Text("변환 완료!")
                            .font(.title)

                        Text("파일 크기: \(formatFileSize(modelState.fileSize))")
                            .font(.caption)
                            .foregroundStyle(.secondary)

                        Button("3D로 보기") {
                            Task {
                                await open3DView(modelState: modelState)
                            }
                        }
                        .buttonStyle(.borderedProminent)

                        Button("닫기") {
                            viewModel.reset()
                            selectedItem = nil
                        }
                        .buttonStyle(.bordered)
                    }

                case .viewing3D:
                    VStack(spacing: 20) {
                        Image(systemName: "visionpro")
                            .font(.system(size: 60))
                            .foregroundStyle(.blue)

                        Text("3D 뷰 표시 중...")
                            .font(.title)

                        Button("3D 뷰 닫기") {
                            Task {
                                await dismissImmersiveSpace()
                                appModel.immersiveSpaceState = .closed
                                viewModel.exit3DView()
                                appModel.activeModelState = nil
                            }
                        }
                        .buttonStyle(.borderedProminent)
                    }

                case .error(let message):
                    VStack(spacing: 20) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .font(.system(size: 60))
                            .foregroundStyle(.red)

                        Text("오류 발생")
                            .font(.title)

                        Text(message)
                            .font(.body)
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)

                        Button("다시 시도") {
                            viewModel.retry()
                            selectedItem = nil
                        }
                        .buttonStyle(.borderedProminent)
                    }

                default:
                    EmptyView()
                }
            }
            .padding(40)
            .background(.regularMaterial)
            .clipShape(RoundedRectangle(cornerRadius: 20))
        }
    }

    // MARK: - Helper Functions

    /// Open cached model directly in 3D view (skip .ready state)
    private func openCachedModel(_ model: ModelState) async {
        appModel.immersiveSpaceState = .inTransition
        appModel.activeModelState = model

        // Don't set .ready state - go directly to immersive space
        switch await openImmersiveSpace(value: model) {
        case .opened:
            appModel.immersiveSpaceState = .open
            // Set .viewing3D state only after space opens
            viewModel.enter3DView(modelState: model)

        case .error:
            appModel.immersiveSpaceState = .closed
            viewModel.appState = .error("3D 뷰를 열 수 없습니다")

        case .userCancelled:
            appModel.immersiveSpaceState = .closed
            viewModel.reset()

        @unknown default:
            appModel.immersiveSpaceState = .closed
            viewModel.reset()
        }
    }

    /// Open 3D view for newly processed model (from .ready state)
    private func open3DView(modelState: ModelState) async {
        appModel.immersiveSpaceState = .inTransition
        appModel.activeModelState = modelState

        switch await openImmersiveSpace(value: modelState) {
        case .opened:
            appModel.immersiveSpaceState = .open
            viewModel.enter3DView(modelState: modelState)

        case .error:
            appModel.immersiveSpaceState = .closed
            viewModel.appState = .error("3D 뷰를 열 수 없습니다")

        case .userCancelled:
            appModel.immersiveSpaceState = .closed
            viewModel.reset()

        @unknown default:
            appModel.immersiveSpaceState = .closed
            viewModel.reset()
        }
    }

    private func formatFileSize(_ bytes: Int64) -> String {
        let formatter = ByteCountFormatter()
        formatter.allowedUnits = [.useMB]
        formatter.countStyle = .file
        return formatter.string(fromByteCount: bytes)
    }
}

#Preview(windowStyle: .automatic) {
    ContentView()
        .environment(AppModel())
}
