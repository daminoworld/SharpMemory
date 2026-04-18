//
//  NetworkService.swift
//  SharpMemory
//
//  Network service for communicating with SHARP inference server
//

import Foundation
import UIKit

/// Job status returned from server
enum JobStatus {
    case queued
    case processing(progress: Double?)
    case completed(plyUrl: String)
    case failed(error: String)
}

/// Network service protocol
protocol NetworkService: Sendable {
    /// Upload image to server and get job ID
    func uploadImage(_ data: Data, progressHandler: @escaping @MainActor @Sendable (Double) -> Void) async throws -> String

    /// Poll job status (single check)
    func getJobStatus(_ jobId: String) async throws -> JobStatus

    /// Poll job status until completed or failed
    func pollJobStatus(_ jobId: String, progressHandler: @escaping @MainActor @Sendable (Double?) -> Void) async throws -> JobStatus
    func streamJobStatus(_ jobId: String, progressHandler: @escaping @MainActor @Sendable (Double?) -> Void) async throws -> JobStatus

    /// Download PLY file
    func downloadPLY(_ jobId: String, progressHandler: @escaping @MainActor @Sendable (Double) -> Void) async throws -> Data
}

/// Network errors
enum NetworkError: LocalizedError {
    case invalidURL
    case invalidResponse
    case timeout
    case serverError(Int, String)
    case decodingError

    var errorDescription: String? {
        switch self {
        case .invalidURL:
            return "잘못된 URL입니다."
        case .invalidResponse:
            return "서버 응답이 올바르지 않습니다."
        case .timeout:
            return "요청 시간이 초과되었습니다."
        case .serverError(let code, let message):
            return "서버 오류 (\(code)): \(message)"
        case .decodingError:
            return "응답 파싱에 실패했습니다."
        }
    }
}

/// Response structures
struct JobResponse: Codable {
    let jobId: String

    enum CodingKeys: String, CodingKey {
        case jobId = "job_id"
    }
}

struct JobStatusResponse: Codable {
    let jobId: String
    let status: String
    let progress: Double?
    let errorMessage: String?

    enum CodingKeys: String, CodingKey {
        case jobId = "job_id"
        case status
        case progress
        case errorMessage = "error_message"
    }
}

struct JobStatusStreamResponse: Codable {
    let jobId: String
    let status: String
    let progress: Double?
    let errorMessage: String?

    enum CodingKeys: String, CodingKey {
        case jobId = "job_id"
        case status
        case progress
        case errorMessage = "error_message"
    }
}

/// Network service implementation
class NetworkServiceImpl: NetworkService {
    private let baseURL: URL
    private let session: URLSession

    /// Timeouts
    private let uploadTimeout: TimeInterval = 180  // 3 minutes to handle server processing
    private let pollInterval: TimeInterval = 0.2
    private let maxPollAttempts = 1500  // 300 seconds (5 minutes) max - allows for CPU processing

    init(baseURL: String? = nil) {
        let urlString: String

        if let baseURL = baseURL {
            urlString = baseURL
        } else if let devURL = DevConfig.serverBaseURL {
            urlString = devURL
        } else {
            urlString = "http://localhost:8000"
        }

        guard let url = URL(string: urlString) else {
            fatalError("Invalid base URL: \(urlString)")
        }
        self.baseURL = url

        let config = URLSessionConfiguration.default
        config.timeoutIntervalForRequest = uploadTimeout
        config.timeoutIntervalForResource = uploadTimeout * 2
        self.session = URLSession(configuration: config)

        #if targetEnvironment(simulator)
        let environment = "Simulator"
        #else
        let environment = "Device"
        #endif

        print("[NetworkService] 🌐 Initialized with base URL: \(urlString)")
        print("[NetworkService] 📱 Running on: \(environment)")
        print("[NetworkService] ⚙️ Upload timeout: \(uploadTimeout)s")
        print("[NetworkService] ⚙️ Poll timeout: \(Double(maxPollAttempts) * pollInterval)s (\(maxPollAttempts) attempts)")
    }

    func uploadImage(_ data: Data, progressHandler: @escaping @MainActor @Sendable (Double) -> Void) async throws -> String {
        print("[NetworkService] 📤 Starting image upload (size: \(data.count) bytes)")
        await MainActor.run {
            progressHandler(0.0)
        }

        // Compress image if needed (max 4096px longest edge, JPEG 85%)
        let compressed = try compressImage(data)
        print("[NetworkService] 🗜️ Compressed to \(compressed.count) bytes")

        // Create multipart/form-data request
        let url = baseURL.appendingPathComponent("/api/predict")
        print("[NetworkService] 🌐 Uploading to: \(url)")

        var request = URLRequest(url: url)
        request.httpMethod = "POST"

        let boundary = UUID().uuidString
        request.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")

        // Build multipart body
        var body = Data()
        body.append("--\(boundary)\r\n".data(using: .utf8)!)
        body.append("Content-Disposition: form-data; name=\"image\"; filename=\"photo.jpg\"\r\n".data(using: .utf8)!)
        body.append("Content-Type: image/jpeg\r\n\r\n".data(using: .utf8)!)
        body.append(compressed)
        body.append("\r\n--\(boundary)--\r\n".data(using: .utf8)!)

        // Upload
        let (data, response) = try await session.upload(for: request, from: body)
        print("[NetworkService] 📨 Upload complete, received response")
        await MainActor.run {
            progressHandler(1.0)
        }

        // Check response
        guard let httpResponse = response as? HTTPURLResponse else {
            print("[NetworkService] ❌ Invalid response type")
            throw NetworkError.invalidResponse
        }

        guard (200...299).contains(httpResponse.statusCode) else {
            let message = String(data: data, encoding: .utf8) ?? "Unknown error"
            print("[NetworkService] ❌ Server error \(httpResponse.statusCode): \(message)")
            throw NetworkError.serverError(httpResponse.statusCode, message)
        }

        // Parse job ID
        let result = try JSONDecoder().decode(JobResponse.self, from: data)
        print("[NetworkService] ✅ Upload successful, job ID: \(result.jobId)")
        return result.jobId
    }

    func getJobStatus(_ jobId: String) async throws -> JobStatus {
        let url = baseURL.appendingPathComponent("/api/status/\(jobId)")
        let (data, response) = try await session.data(from: url)

        guard let httpResponse = response as? HTTPURLResponse else {
            throw NetworkError.invalidResponse
        }

        guard (200...299).contains(httpResponse.statusCode) else {
            let message = String(data: data, encoding: .utf8) ?? "Unknown error"
            throw NetworkError.serverError(httpResponse.statusCode, message)
        }

        let result = try JSONDecoder().decode(JobStatusResponse.self, from: data)
        let normalizedProgress = normalizeProgress(result.progress)

        // Debug logging
        if let progress = normalizedProgress {
            print("[NetworkService] 📊 Status response: status=\(result.status), progress=\(Int(progress * 100))%")
        } else {
            print("[NetworkService] 📊 Status response: status=\(result.status), progress=nil")
        }

        switch result.status {
        case "completed":
            return .completed(plyUrl: "/api/download/\(jobId)")
        case "failed":
            return .failed(error: result.errorMessage ?? "Unknown error")
        case "processing":
            return .processing(progress: normalizedProgress)
        case "queued":
            return .queued
        default:
            throw NetworkError.invalidResponse
        }
    }

    func downloadPLY(_ jobId: String, progressHandler: @escaping @MainActor @Sendable (Double) -> Void) async throws -> Data {
        let url = baseURL.appendingPathComponent("/api/download/\(jobId)")
        let (data, response) = try await session.data(from: url)

        guard let httpResponse = response as? HTTPURLResponse else {
            throw NetworkError.invalidResponse
        }

        guard (200...299).contains(httpResponse.statusCode) else {
            let message = String(data: data, encoding: .utf8) ?? "Unknown error"
            throw NetworkError.serverError(httpResponse.statusCode, message)
        }

        progressHandler(1.0)
        return data
    }

    /// Poll job status until completed or failed
    func pollJobStatus(_ jobId: String, progressHandler: @escaping @MainActor @Sendable (Double?) -> Void) async throws -> JobStatus {
        var attempts = 0
        print("[NetworkService] 🔄 Starting poll for job: \(jobId)")
        print("[NetworkService] ⏱️ Max attempts: \(maxPollAttempts) (timeout: \(Double(maxPollAttempts) * pollInterval)s)")

        while attempts < maxPollAttempts {
            let status = try await getJobStatus(jobId)

            // Log every 10 attempts (every 5 seconds)
            if attempts % 10 == 0 {
                print("[NetworkService] 📊 Attempt \(attempts)/\(maxPollAttempts): \(status)")
            }

            switch status {
            case .completed:
                print("[NetworkService] ✅ Job completed after \(attempts) attempts (\(Double(attempts) * pollInterval)s)")
                await MainActor.run {
                    progressHandler(1.0)
                }
                return status
            case .failed:
                print("[NetworkService] ❌ Job failed after \(attempts) attempts")
                return status
            case .queued, .processing:
                if case .processing(let progress) = status {
                    await MainActor.run {
                        progressHandler(progress)
                    }
                } else {
                    await MainActor.run {
                        progressHandler(nil)
                    }
                }
                try await Task.sleep(for: .milliseconds(Int(pollInterval * 1000)))
                attempts += 1
            }
        }

        print("[NetworkService] ⏰ TIMEOUT after \(attempts) attempts (\(Double(attempts) * pollInterval)s)")
        throw NetworkError.timeout
    }

    func streamJobStatus(_ jobId: String, progressHandler: @escaping @MainActor @Sendable (Double?) -> Void) async throws -> JobStatus {
        let url = baseURL.appendingPathComponent("/api/stream/\(jobId)")
        var request = URLRequest(url: url)
        request.setValue("text/event-stream", forHTTPHeaderField: "Accept")

        print("[NetworkService] 🔌 Opening SSE stream: \(url)")
        let (bytes, response) = try await session.bytes(for: request)
        guard let httpResponse = response as? HTTPURLResponse,
              (200...299).contains(httpResponse.statusCode) else {
            print("[NetworkService] ❌ SSE stream failed: invalid response")
            throw NetworkError.invalidResponse
        }

        for try await line in bytes.lines {
            print("[NetworkService] 🔹 SSE line: \(line)")
            guard line.hasPrefix("data: ") else { continue }
            let dataString = String(line.dropFirst(6))
            guard let data = dataString.data(using: .utf8) else { continue }
            let event = try JSONDecoder().decode(JobStatusStreamResponse.self, from: data)
            let normalizedProgress = normalizeProgress(event.progress)

            switch event.status {
            case "completed":
                await MainActor.run {
                    progressHandler(1.0)
                }
                return .completed(plyUrl: "/api/download/\(jobId)")
            case "failed":
                return .failed(error: event.errorMessage ?? "Unknown error")
            case "processing":
                await MainActor.run {
                    progressHandler(normalizedProgress)
                }
            case "queued":
                await MainActor.run {
                    progressHandler(normalizedProgress ?? 0.0)
                }
            default:
                continue
            }
        }

        throw NetworkError.timeout
    }

    // MARK: - Private Helpers

    private func compressImage(_ data: Data) throws -> Data {
        #if os(iOS) || os(visionOS)
        guard let image = UIImage(data: data) else {
            throw PhotoProcessingError.compressionFailed
        }

        let maxDimension: CGFloat = 4096
        let size = image.size
        let longestSide = max(size.width, size.height)

        if longestSide <= maxDimension {
            // Already small enough, just convert to JPEG
            return image.jpegData(compressionQuality: 0.85) ?? data
        }

        // Resize maintaining aspect ratio
        let scale = maxDimension / longestSide
        let newSize = CGSize(
            width: size.width * scale,
            height: size.height * scale
        )

        let renderer = UIGraphicsImageRenderer(size: newSize)
        let resizedImage = renderer.image { _ in
            image.draw(in: CGRect(origin: .zero, size: newSize))
        }

        return resizedImage.jpegData(compressionQuality: 0.85) ?? data
        #else
        return data
        #endif
    }

    private func normalizeProgress(_ progress: Double?) -> Double? {
        guard let progress else { return nil }
        let normalized = progress > 1.0 ? progress / 100.0 : progress
        return min(max(normalized, 0.0), 1.0)
    }
}
