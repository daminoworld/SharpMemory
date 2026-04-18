//
//  AppState.swift
//  SharpMemory
//
//  App state definitions for photo processing workflow
//

import Foundation

/// Represents the current state of the app during photo processing
enum AppState: Equatable {
    /// Idle state - ready to select a photo
    case idle

    /// Uploading photo to server
    case uploading(progress: Double)

    /// Server is processing the image
    case processing(jobId: String, progress: Double?)

    /// Downloading generated PLY file
    case downloading(progress: Double)

    /// Ready to view in 3D - PLY file is cached locally
    case ready(modelState: ModelState)

    /// Error occurred during processing
    case error(String)

    /// Immersive space is currently shown
    case viewing3D(modelState: ModelState)
}

/// Error types for photo processing
enum PhotoProcessingError: LocalizedError {
    case photoLoadFailed
    case compressionFailed
    case uploadFailed(underlying: Error)
    case serverError(statusCode: Int, message: String)
    case networkTimeout
    case downloadFailed(underlying: Error)
    case cachingFailed(underlying: Error)
    case plyLoadFailed(underlying: Error)
    case rendererInitFailed

    var errorDescription: String? {
        switch self {
        case .photoLoadFailed:
            return "사진을 불러오는데 실패했습니다. 다시 시도해주세요."
        case .compressionFailed:
            return "사진 압축에 실패했습니다."
        case .uploadFailed:
            return "업로드에 실패했습니다. 인터넷 연결을 확인하고 다시 시도해주세요."
        case .serverError(let code, let message):
            return "서버 오류 (\(code)): \(message)"
        case .networkTimeout:
            return "요청 시간이 초과되었습니다. 인터넷 연결을 확인해주세요."
        case .downloadFailed:
            return "다운로드에 실패했습니다."
        case .cachingFailed:
            return "파일 저장에 실패했습니다."
        case .plyLoadFailed:
            return "3D 모델 로드에 실패했습니다."
        case .rendererInitFailed:
            return "렌더러 초기화에 실패했습니다."
        }
    }

    var recoverySuggestion: String? {
        switch self {
        case .uploadFailed, .networkTimeout:
            return "인터넷 연결을 확인한 후 다시 시도해주세요."
        case .serverError:
            return "잠시 후 다시 시도해주세요."
        case .cachingFailed:
            return "디바이스 저장 공간을 확인해주세요."
        default:
            return "다시 시도해주세요."
        }
    }
}
