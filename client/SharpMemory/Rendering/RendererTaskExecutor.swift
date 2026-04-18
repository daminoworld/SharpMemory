//
//  RendererTaskExecutor.swift
//  SharpMemory
//
//  Task executor for render thread
//

#if os(visionOS)
import Foundation

/// Task executor for render thread operations
final class RendererTaskExecutor: TaskExecutor {
    static let shared = RendererTaskExecutor()

    private let queue = DispatchQueue(
        label: "com.sharpmemory.RenderThreadQueue",
        qos: .userInteractive
    )

    private init() {}

    func enqueue(_ job: UnownedJob) {
        queue.async {
            job.runSynchronously(on: self.asUnownedSerialExecutor())
        }
    }

    nonisolated func asUnownedSerialExecutor() -> UnownedTaskExecutor {
        UnownedTaskExecutor(ordinary: self)
    }
}
#endif
