//
//  CacheManager.swift
//  SharpMemory
//
//  Manages local caching of PLY files
//

import Foundation

/// Cache manager for storing and retrieving PLY files
actor CacheManager {
    static let shared = CacheManager()

    private let cacheDirectory: URL
    private let thumbnailsDirectory: URL
    private let metadataFile: URL
    private var metadata: [ModelState] = []

    init() {
        // Get app support directory
        let appSupport = FileManager.default.urls(
            for: .applicationSupportDirectory,
            in: .userDomainMask
        )[0]

        cacheDirectory = appSupport.appendingPathComponent("SharpMemory/cache")
        thumbnailsDirectory = cacheDirectory.appendingPathComponent("thumbnails")
        metadataFile = appSupport.appendingPathComponent("SharpMemory/metadata.json")

        // Create cache directories if needed
        try? FileManager.default.createDirectory(
            at: cacheDirectory,
            withIntermediateDirectories: true
        )
        try? FileManager.default.createDirectory(
            at: thumbnailsDirectory,
            withIntermediateDirectories: true
        )

        // Load existing metadata
        let loadedMetadata = Self.loadMetadata(from: metadataFile)

        // Fix any incorrect paths from previous app container (nonisolated)
        self.metadata = Self.fixModelPaths(
            loadedMetadata,
            cacheDirectory: cacheDirectory,
            thumbnailsDirectory: thumbnailsDirectory,
            metadataFile: metadataFile
        )
    }

    /// Save thumbnail image data
    func saveThumbnail(imageData: Data, modelId: UUID) throws -> URL {
        let thumbnailURL = thumbnailsDirectory.appendingPathComponent("\(modelId.uuidString).jpg")
        try imageData.write(to: thumbnailURL)
        return thumbnailURL
    }

    /// Save PLY data to cache and return ModelState
    func saveModel(plyData: Data, photoIdentifier: String, thumbnailData: Data? = nil, originalFilename: String? = nil) throws -> ModelState {
        let id = UUID()
        let plyURL = cacheDirectory.appendingPathComponent("\(id.uuidString).ply")

        // Write PLY file
        try plyData.write(to: plyURL)

        // Save thumbnail if provided
        var thumbnailURL: URL?
        if let thumbnailData = thumbnailData {
            thumbnailURL = try? saveThumbnail(imageData: thumbnailData, modelId: id)
        }

        // Create model state
        let modelState = ModelState(
            id: id,
            plyFileURL: plyURL,
            photoIdentifier: photoIdentifier,
            createdAt: Date(),
            fileSize: Int64(plyData.count),
            thumbnailURL: thumbnailURL,
            originalFilename: originalFilename
        )

        // Add to metadata and save
        metadata.append(modelState)
        try saveMetadata()

        return modelState
    }

    /// Get cached model for photo identifier
    func getCachedModel(photoIdentifier: String) -> ModelState? {
        return metadata.first { $0.photoIdentifier == photoIdentifier }
    }

    /// Get all cached models
    func getAllCachedModels() -> [ModelState] {
        return metadata
    }

    /// Delete cached model
    func deleteCachedModel(id: UUID) throws {
        guard let model = metadata.first(where: { $0.id == id }) else {
            return
        }

        // Delete PLY file
        try FileManager.default.removeItem(at: model.plyFileURL)

        // Delete thumbnail if exists
        if let thumbnailURL = model.thumbnailURL {
            try? FileManager.default.removeItem(at: thumbnailURL)
        }

        // Remove from metadata
        metadata.removeAll { $0.id == id }
        try saveMetadata()
    }

    /// Get total cache size in bytes
    func getCacheSize() -> Int64 {
        return metadata.reduce(0) { $0 + $1.fileSize }
    }

    /// Clear old cache if size exceeds threshold
    func clearOldCacheIfNeeded(maxSizeBytes: Int64 = 500 * 1024 * 1024) throws {
        let currentSize = getCacheSize()

        if currentSize > maxSizeBytes {
            // Sort by date (oldest first)
            let sorted = metadata.sorted { $0.createdAt < $1.createdAt }

            var sizeToDelete = currentSize - maxSizeBytes
            var deletedCount = 0

            for model in sorted {
                if sizeToDelete <= 0 { break }

                try? FileManager.default.removeItem(at: model.plyFileURL)
                if let thumbnailURL = model.thumbnailURL {
                    try? FileManager.default.removeItem(at: thumbnailURL)
                }
                sizeToDelete -= model.fileSize
                deletedCount += 1
            }

            // Update metadata
            metadata = metadata.filter { model in
                !sorted.prefix(deletedCount).contains { $0.id == model.id }
            }
            try saveMetadata()
        }
    }

    // MARK: - Private Methods

    nonisolated private static func loadMetadata(from url: URL) -> [ModelState] {
        guard let data = try? Data(contentsOf: url),
              let models = try? JSONDecoder().decode([ModelState].self, from: data) else {
            return []
        }
        return models
    }

    /// Fix paths for models with incorrect container paths
    nonisolated private static func fixModelPaths(
        _ models: [ModelState],
        cacheDirectory: URL,
        thumbnailsDirectory: URL,
        metadataFile: URL
    ) -> [ModelState] {
        var needsUpdate = false

        let fixedModels = models.compactMap { model -> ModelState? in
            // Extract just the filename from the PLY URL
            let plyFilename = model.plyFileURL.lastPathComponent
            let correctPLYURL = cacheDirectory.appendingPathComponent(plyFilename)

            // Check if PLY file exists at the correct path
            guard FileManager.default.fileExists(atPath: correctPLYURL.path) else {
                print("[CacheManager] ⚠️ PLY file not found, removing from metadata: \(plyFilename)")
                needsUpdate = true
                return nil
            }

            // Fix thumbnail URL if it exists
            var correctThumbnailURL: URL? = model.thumbnailURL
            var thumbnailNeedsFixing = false

            if let thumbnailURL = model.thumbnailURL {
                let thumbnailFilename = thumbnailURL.lastPathComponent
                let expectedThumbnailURL = thumbnailsDirectory.appendingPathComponent(thumbnailFilename)

                // If thumbnail doesn't exist at expected path, set to nil
                if !FileManager.default.fileExists(atPath: expectedThumbnailURL.path) {
                    print("[CacheManager] ⚠️ Thumbnail not found, removing reference: \(thumbnailFilename)")
                    correctThumbnailURL = nil
                    thumbnailNeedsFixing = true
                } else if thumbnailURL != expectedThumbnailURL {
                    correctThumbnailURL = expectedThumbnailURL
                    thumbnailNeedsFixing = true
                }
            }

            // Check if path needs fixing
            if model.plyFileURL != correctPLYURL || thumbnailNeedsFixing {
                print("[CacheManager] 🔧 Fixing paths for: \(plyFilename)")
                needsUpdate = true

                return ModelState(
                    id: model.id,
                    plyFileURL: correctPLYURL,
                    photoIdentifier: model.photoIdentifier,
                    createdAt: model.createdAt,
                    fileSize: model.fileSize,
                    thumbnailURL: correctThumbnailURL,
                    originalFilename: model.originalFilename
                )
            }

            return model
        }

        // Save updated metadata if needed
        if needsUpdate {
            do {
                let data = try JSONEncoder().encode(fixedModels)
                try data.write(to: metadataFile)
                print("[CacheManager] 💾 Updated metadata with fixed paths")
            } catch {
                print("[CacheManager] ⚠️ Failed to save updated metadata: \(error)")
            }
        }

        return fixedModels
    }

    private func saveMetadata() throws {
        let data = try JSONEncoder().encode(metadata)
        try data.write(to: metadataFile)
    }
}
