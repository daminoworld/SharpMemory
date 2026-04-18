//
//  GalleryGridItem.swift
//  SharpMemory
//
//  Grid item component for displaying 3D memory thumbnails
//

import SwiftUI

/// Grid item view for a single 3D memory thumbnail
struct GalleryGridItem: View {
    let model: ModelState
    let onTap: () -> Void
    let onDelete: () -> Void

    var body: some View {
        VStack(spacing: 8) {
            // Thumbnail
            Group {
                if let thumbnailURL = model.thumbnailURL {
                    AsyncImage(url: thumbnailURL) { phase in
                        switch phase {
                        case .empty:
                            ProgressView()
                                .frame(width: 200, height: 200)
                        case .success(let image):
                            image
                                .resizable()
                                .aspectRatio(contentMode: .fill)
                                .frame(width: 200, height: 200)
                                .clipShape(RoundedRectangle(cornerRadius: 12))
                        case .failure:
                            placeholderImage
                        @unknown default:
                            placeholderImage
                        }
                    }
                } else {
                    placeholderImage
                }
            }
            .overlay(alignment: .topTrailing) {
                // Delete button
                Button(action: onDelete) {
                    Image(systemName: "trash.circle.fill")
                        .font(.title2)
                        .foregroundStyle(.white, .red)
                        .shadow(radius: 2)
                }
                .padding(8)
                .buttonStyle(.borderless)
            }

            // Metadata
            VStack(alignment: .leading, spacing: 4) {
                Text(model.originalFilename ?? "3D Memory")
                    .font(.caption)
                    .lineLimit(1)
                    .foregroundStyle(.primary)

                HStack {
                    Text(formatFileSize(model.fileSize))
                        .font(.caption2)
                        .foregroundStyle(.secondary)

                    Spacer()

                    Text(model.createdAt, style: .date)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
            }
            .frame(width: 200)
        }
        .contentShape(Rectangle())
        .onTapGesture(perform: onTap)
    }

    private var placeholderImage: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 12)
                .fill(.quaternary)
            
            VStack(spacing: 8) {
                Image(systemName: "cube.transparent")
                    .font(.system(size: 50))
                    .foregroundStyle(.secondary)
                
                Text("3D")
                    .font(.caption)
                    .fontWeight(.medium)
                    .foregroundStyle(.secondary)
            }
        }
        .frame(width: 200, height: 200)
    }

    private func formatFileSize(_ bytes: Int64) -> String {
        let formatter = ByteCountFormatter()
        formatter.countStyle = .file
        return formatter.string(fromByteCount: bytes)
    }
}
