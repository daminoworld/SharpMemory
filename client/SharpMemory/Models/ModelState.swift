//
//  ModelState.swift
//  SharpMemory
//
//  Represents a cached 3D model ready for rendering
//

import Foundation

/// Represents a cached PLY model that can be rendered in 3D
struct ModelState: Hashable, Codable, Identifiable {
    /// Unique identifier for this model
    let id: UUID

    /// Local URL to the PLY file
    let plyFileURL: URL

    /// Identifier of the original photo (from PhotosPicker)
    let photoIdentifier: String

    /// When this model was created
    let createdAt: Date

    /// File size in bytes
    let fileSize: Int64

    /// Optional URL to thumbnail image
    let thumbnailURL: URL?

    /// Optional original filename for display
    let originalFilename: String?

    /// Initialize a new model state
    nonisolated init(id: UUID = UUID(),
                     plyFileURL: URL,
                     photoIdentifier: String,
                     createdAt: Date = Date(),
                     fileSize: Int64,
                     thumbnailURL: URL? = nil,
                     originalFilename: String? = nil) {
        self.id = id
        self.plyFileURL = plyFileURL
        self.photoIdentifier = photoIdentifier
        self.createdAt = createdAt
        self.fileSize = fileSize
        self.thumbnailURL = thumbnailURL
        self.originalFilename = originalFilename
    }

    /// For Hashable conformance (required for ImmersiveSpace binding)
    func hash(into hasher: inout Hasher) {
        hasher.combine(id)
    }

    /// For Equatable conformance
    static func == (lhs: ModelState, rhs: ModelState) -> Bool {
        lhs.id == rhs.id
    }
}
