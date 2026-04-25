//
//  PhotoProcessingViewModel.swift
//  SharpMemory
//
//  Manages photo processing workflow state
//

import Foundation
import PhotosUI
import SwiftUI

/// View model for photo processing workflow
@MainActor
@Observable
class PhotoProcessingViewModel {
    /// Current app state
    var appState: AppState = .idle

    /// Whether immersive space is currently shown
    var isImmersiveSpaceShown = false

    // Services
    private let networkService: NetworkService
    private let cacheManager: CacheManager

    init(networkService: NetworkService? = nil, cacheManager: CacheManager? = nil) {
        self.networkService = networkService ?? NetworkServiceImpl()
        self.cacheManager = cacheManager ?? CacheManager.shared
    }

    /// Process a selected photo
    func processPhoto(_ item: PhotosPickerItem?) async {
        guard let item = item else { return }

        print("[ViewModel] 🎬 Starting photo processing")

        // Generate display name based on timestamp
        let dateFormatter = DateFormatter()
        dateFormatter.dateFormat = "yyyy-MM-dd HH:mm"
        let displayName = "3D Memory \(dateFormatter.string(from: Date()))"

        do {
            // 1. Load image data
            appState = .uploading(progress: 0)
            print("[ViewModel] 📸 Loading image data from Photos library")

            guard let data = try await item.loadTransferable(type: Data.self) else {
                print("[ViewModel] ❌ Failed to load image data")
                throw PhotoProcessingError.photoLoadFailed
            }
            print("[ViewModel] ✅ Image loaded: \(data.count) bytes")

            // Check if already cached
            if let identifier = item.itemIdentifier,
               let cachedModel = await cacheManager.getCachedModel(photoIdentifier: identifier) {
                print("[ViewModel] 💾 Found cached model, skipping processing")
                appState = .ready(modelState: cachedModel)
                return
            }

            // 2. Upload to server
            print("[ViewModel] 📤 Uploading to server...")
            let jobId = try await networkService.uploadImage(data) { progress in
                self.appState = .uploading(progress: progress)
            }
            print("[ViewModel] ✅ Upload complete, job ID: \(jobId)")

            // 3. Poll for completion with progress updates
            appState = .processing(jobId: jobId, progress: nil)
            print("[ViewModel] ⏳ Polling for job completion...")

            let finalStatus: JobStatus
            do {
                finalStatus = try await networkService.streamJobStatus(jobId) { progress in
                    self.appState = .processing(jobId: jobId, progress: progress)
                    if let progress = progress {
                        print("[ViewModel] 📊 Progress: \(Int(progress * 100))%")
                    }
                }
            } catch {
                print("[ViewModel] ⚠️ Stream failed, falling back to polling: \(error.localizedDescription)")
                finalStatus = try await networkService.pollJobStatus(jobId) { progress in
                    self.appState = .processing(jobId: jobId, progress: progress)
                    if let progress = progress {
                        print("[ViewModel] 📊 Progress: \(Int(progress * 100))%")
                    }
                }
            }

            if case .failed(let error) = finalStatus {
                print("[ViewModel] ❌ Job failed: \(error)")
                throw PhotoProcessingError.serverError(statusCode: 500, message: error)
            }
            print("[ViewModel] ✅ Job completed successfully")

            // 4. Download PLY
            appState = .downloading(progress: 0)
            print("[ViewModel] 📥 Downloading PLY file...")
            let plyData = try await networkService.downloadPLY(jobId) { progress in
                self.appState = .downloading(progress: progress)
            }
            print("[ViewModel] ✅ Downloaded \(plyData.count) bytes")

            // 5. Generate thumbnail
            print("[ViewModel] 🖼️ Generating thumbnail...")
            let thumbnailData = try? generateThumbnail(from: data, maxSize: 300)

            // 6. Cache PLY and thumbnail
            print("[ViewModel] 💾 Caching PLY file and thumbnail...")
            let modelState = try await cacheManager.saveModel(
                plyData: plyData,
                photoIdentifier: item.itemIdentifier ?? UUID().uuidString,
                thumbnailData: thumbnailData,
                originalFilename: displayName
            )
            print("[ViewModel] ✅ Cached at: \(modelState.plyFileURL.path)")

            // 7. Ready to view
            appState = .ready(modelState: modelState)
            print("[ViewModel] 🎉 Photo processing complete!")

            // Clean up old cache if needed
            try? await cacheManager.clearOldCacheIfNeeded()

        } catch let error as PhotoProcessingError {
            print("[ViewModel] ❌ Processing error: \(error.localizedDescription)")
            appState = .error(error.localizedDescription)
        } catch {
            print("[ViewModel] ❌ Unexpected error: \(error.localizedDescription)")
            appState = .error(error.localizedDescription)
        }
    }
    
    /// Import a PLY file directly (skip server conversion)
    func importPLYFile(_ url: URL) async {
        print("[ViewModel] 🎬 Starting direct PLY import: \(url.lastPathComponent)")
        
        // Generate display name based on filename and timestamp
        let dateFormatter = DateFormatter()
        dateFormatter.dateFormat = "yyyy-MM-dd HH:mm"
        let baseName = url.deletingPathExtension().lastPathComponent
        let displayName = "\(baseName) (\(dateFormatter.string(from: Date())))"
        
        do {
            // Start security scoped access
            guard url.startAccessingSecurityScopedResource() else {
                throw PhotoProcessingError.photoLoadFailed
            }
            defer { url.stopAccessingSecurityScopedResource() }
            
            // Show loading state
            appState = .downloading(progress: 0.5)
            print("[ViewModel] 📂 Reading PLY file...")
            
            // Read PLY file data
            let plyData = try Data(contentsOf: url)
            print("[ViewModel] ✅ PLY file loaded: \(plyData.count) bytes")
            
            appState = .downloading(progress: 1.0)
            
            // Generate unique identifier for this import
            let importIdentifier = "import_\(UUID().uuidString)"
            
            // Cache the PLY file (no thumbnail for imported files)
            print("[ViewModel] 💾 Caching imported PLY file...")
            let modelState = try await cacheManager.saveModel(
                plyData: plyData,
                photoIdentifier: importIdentifier,
                thumbnailData: nil,
                originalFilename: displayName
            )
            print("[ViewModel] ✅ Cached at: \(modelState.plyFileURL.path)")
            
            // Ready to view
            appState = .ready(modelState: modelState)
            print("[ViewModel] 🎉 PLY import complete!")
            
        } catch {
            print("[ViewModel] ❌ Import error: \(error.localizedDescription)")
            appState = .error("PLY 파일 가져오기 실패: \(error.localizedDescription)")
        }
    }

    /// Retry after error
    func retry() {
        appState = .idle
    }

    /// Enter 3D viewing mode
    func enter3DView(modelState: ModelState) {
        appState = .viewing3D(modelState: modelState)
        isImmersiveSpaceShown = true
    }

    /// Exit 3D viewing mode
    func exit3DView() {
        // Simply go back to idle state
        // (Cached models were never in .ready state, so don't go back to it)
        appState = .idle
        isImmersiveSpaceShown = false
    }

    /// Reset to initial state
    func reset() {
        appState = .idle
        isImmersiveSpaceShown = false
    }

    // MARK: - Private Helpers

    /// Generate thumbnail from image data
    private func generateThumbnail(from data: Data, maxSize: CGFloat) throws -> Data? {
        #if os(iOS) || os(visionOS)
        guard let image = UIImage(data: data) else { return nil }

        let size = image.size
        let longestSide = max(size.width, size.height)

        // If image is already smaller than max size, just compress
        if longestSide <= maxSize {
            return image.jpegData(compressionQuality: 0.8)
        }

        // Calculate new size maintaining aspect ratio
        let scale = maxSize / longestSide
        let newSize = CGSize(
            width: size.width * scale,
            height: size.height * scale
        )

        // Render resized image
        let renderer = UIGraphicsImageRenderer(size: newSize)
        let thumbnail = renderer.image { _ in
            image.draw(in: CGRect(origin: .zero, size: newSize))
        }

        return thumbnail.jpegData(compressionQuality: 0.8)
        #else
        return nil
        #endif
    }
}
