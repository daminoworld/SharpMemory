//
//  GalleryViewModel.swift
//  SharpMemory
//
//  Manages gallery state and cached models
//

import Foundation
import SwiftUI

/// View model for gallery functionality
@MainActor
@Observable
class GalleryViewModel {
    /// List of cached models
    var cachedModels: [ModelState] = []

    /// Loading state
    var isLoading: Bool = false

    /// Error message if any
    var errorMessage: String?

    // Services
    private let cacheManager: CacheManager

    init(cacheManager: CacheManager? = nil) {
        self.cacheManager = cacheManager ?? CacheManager.shared
    }

    /// Load all cached models
    func loadCachedModels() async {
        print("[GalleryViewModel] 🔄 Starting to load cached models...")
        isLoading = true
        errorMessage = nil
        defer {
            isLoading = false
            print("[GalleryViewModel] ✅ Loading complete (isLoading set to false)")
        }

        do {
            cachedModels = await cacheManager.getAllCachedModels()
                .sorted { $0.createdAt > $1.createdAt }  // Newest first
            print("[GalleryViewModel] ✅ Loaded \(cachedModels.count) cached models")
        } catch {
            errorMessage = "캐시 로딩 실패: \(error.localizedDescription)"
            print("[GalleryViewModel] ❌ Failed to load cached models: \(error)")
        }
    }

    /// Delete a model from cache
    func deleteModel(_ model: ModelState) async {
        do {
            try await cacheManager.deleteCachedModel(id: model.id)
            print("[GalleryViewModel] ✅ Deleted model: \(model.id)")
            await loadCachedModels()
        } catch {
            errorMessage = "삭제 실패: \(error.localizedDescription)"
            print("[GalleryViewModel] ❌ Failed to delete model: \(error)")
        }
    }
}
