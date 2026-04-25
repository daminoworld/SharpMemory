import Metal
import simd
import SortBridge

import Synchronization

/**
 SplatSorter creates a sorted list of splat indices across multiple chunks. It is given a reference to
 an array of chunk buffers (each a MetalBuffer<EncodedSplatPoint>), which may be periodically updated
 using the exclusive access mechanism described below. On each frame, a renderer provides the latest camera
 pose, and then obtains a reference to the latest sorted list of chunked splat indices, which may be one or
 more frames out-of-date. After rendering is completed, it explicitly releases this reference. Between
 obtaining and releasing this reference, the buffer is guaranteed not to be modified.

 ## Buffer Management

 The splat sorter maintains N index buffers (where N=3). Each buffer has:
 - A reference count tracking how many frames currently hold references to it
 - A validity flag indicating whether it can be provided to new frames

 Initially, all buffers are invalid until the first sort completes. Multiple frames may hold references to
 the same buffer simultaneously; the buffer count N is independent of maxSimultaneousRenders.

 ## Obtaining Index Buffers

 Two APIs are provided for obtaining sorted index buffers. The scoped version is preferred:

 ```swift
 // Preferred: scoped access, automatically releases when done
 await sorter.withSortedIndices { buffer in
     renderEncoder.setVertexBuffer(buffer.buffer, offset: 0, index: .splatIndex)
     // ... render ...
 }

 // Alternative: explicit obtain/release (use when scoped access isn't practical)
 if let buffer = await sorter.obtainSortedIndices() {
     defer { sorter.releaseSortedIndices(buffer) }
     // ... render ...
 }
 ```

 When a frame requests a buffer reference:
 - If a valid buffer exists, its reference count is incremented and the buffer is returned
 - If no valid buffer exists, the call awaits (Swift Concurrency-friendly) until one becomes available

 When a frame releases its reference (explicitly or when the scoped closure exits), the buffer's
 reference count is decremented. Buffers are identified by object identity.

 ## Sorting

 The splat sorter maintains an asynchronous sorting loop on a secondary thread, running whenever the camera
 pose or chunk data has changed since the last sort began. Each sort iteration:
 1. Iterates over all enabled chunks and computes depth for each splat
 2. Sorts that list by depth
 3. Writes the sorted indices (chunk index + local splat index) to a buffer, which becomes valid

 When starting a new sort, the sorter selects any buffer with reference count zero. If no such buffer
 exists, the sort awaits until one becomes available.

 If invalidation is requested while a sort is in progress, the resulting buffer is pre-marked as invalid,
 effectively canceling that sort's usefulness without the complexity of actual cancellation.

 ## Exclusive Access for Chunk Updates

 To safely update chunks, callers use:

 ```swift
 func withExclusiveAccess(invalidateIndexBuffers: Bool = true, _ body: () async throws -> Void) async rethrows
 ```

 This method:
 1. Awaits until the sorter is not actively reading chunk data (not in phase 1 of a sort)
 2. While the body executes, blocks new sort iterations from starting and new buffer references from
    being obtained (callers await until exclusive access ends)
 3. If `invalidateIndexBuffers` is true (the default): awaits until all buffer references are released,
    then marks all buffers as invalid (preventing references until a new sort completes)
 4. If `invalidateIndexBuffers` is false: allows existing frames to continue using their (now potentially
    stale) buffer references—useful when merely appending new splats where existing indices remain valid
 */
class SplatSorter: @unchecked Sendable {

    // MARK: - Constants

    private static var bufferCount: Int { 3 }
    private static var pollIntervalNanoseconds: UInt64 { 1_000_000 } // 1ms

    // MARK: - Types

    /// Represents a chunk for sorting purposes
    struct ChunkReference {
        var chunkIndex: UInt16
        let buffer: MetalBuffer<EncodedSplatPoint>
    }

    private struct IndexBuffer {
        let buffer: MetalBuffer<ChunkedSplatIndex>
        var referenceCount: Int = 0
        var isValid: Bool = false
    }

    private struct State {
        var indexBuffers: [IndexBuffer]
        var sortingBufferIndex: Int? = nil
        var mostRecentValidBufferIndex: Int? = nil
        var hasExclusiveAccess: Bool = false
        var pendingInvalidation: Bool = false  // If true, in-progress sort result should be marked invalid
        var cameraPose = CameraPose(position: .zero, forward: SIMD3(0, 0, -1))
        var needsSort: Bool = false
        var chunks: [ChunkReference] = []
        var chunkGeneration: UInt64 = 0  // Incremented on chunk changes; prevents stale sorts from overwriting patched buffers
        var isReadingChunks: Bool = false  // True during phase 1 of sort (reading splat positions)
        var sortLoopRunning: Bool = false
        var pendingSortCompletionHandlers: [@Sendable () -> Void] = []
    }

    struct CameraPose: Equatable {
        var position: SIMD3<Float>
        var forward: SIMD3<Float>
        // Separate matrices for frustum culling (matches shader's 2-step multiply)
        var viewMatrix: float4x4?
        var projectionMatrix: float4x4?

        static func == (lhs: CameraPose, rhs: CameraPose) -> Bool {
            lhs.position == rhs.position && lhs.forward == rhs.forward
        }
    }

    // MARK: - State

    private let state: Mutex<State>
    private let device: MTLDevice

    /// Called when a sort starts.
    /// Called from a background thread.
    var onSortStart: (@Sendable () -> Void)?
    /// Called when a sort completes. Parameters: duration, visible splat count, total splat count.
    /// Called from a background thread.
    var onSortComplete: (@Sendable (TimeInterval, Int, Int) -> Void)?

    // Temporary storage for sorting (reused across iterations, only accessed from sort task)
    // Packed UInt64 keys for C++ std::sort / std::nth_element (eliminates Swift closure overhead).
    // For importance capping: high 32 bits = sortable importance bits, low 32 bits = flat index
    // For depth sort:         high 32 bits = sortable depth bits,      low 32 bits = flat index
    private var sortKeysImportance: UnsafeMutableBufferPointer<UInt64>?
    private var sortKeysDepth: UnsafeMutableBufferPointer<UInt64>?
    private var sortKeysTemp: UnsafeMutableBufferPointer<UInt64>?  // Scratch buffer for aliasing-safe copy
    private var sortKeyCapacity: Int = 0
    // Parallel arrays for chunk/splat mapping (indexed by flat index)
    private var chunkIndices: [UInt16] = []
    private var splatIndices: [UInt32] = []
    // Frustum culling validation state:
    // - sortCountWithMatrices: counts sorts since matrices became available (warmup period)
    // - frustumCullingReady: once true, 0-visible results are trusted (model genuinely off-screen)
    // World tracking needs ~1s to stabilize; skip culling during warmup to avoid model disappearance.
    private var sortCountWithMatrices: Int = 0
    private static let frustumCullingWarmupSorts = 15  // ~15 × 72ms ≈ 1s warmup
    private static let frustumCullingMinVisibleRatio: Float = 0.05  // 5% minimum to validate matrices
    private var frustumCullingReady: Bool = false

    /// Maximum splats to render per frame. When visible splats exceed this,
    /// the sorter keeps only the top-N by visual importance (opacity / distance²).
    var maxRenderCount: Int = 800_000


    // MARK: - Initialization

    init(device: MTLDevice) throws {
        self.device = device

        var indexBuffers: [IndexBuffer] = []
        for _ in 0..<Self.bufferCount {
            let buffer = try MetalBuffer<ChunkedSplatIndex>(device: device)
            indexBuffers.append(IndexBuffer(buffer: buffer))
        }

        self.state = Mutex(State(indexBuffers: indexBuffers))
    }

    // MARK: - Chunk Management

    /// The current chunks being sorted. Update via `withExclusiveAccess` for thread safety.
    var chunks: [ChunkReference] {
        get { state.withLock { $0.chunks } }
    }

    /// Total splat count across all chunks
    var totalSplatCount: Int {
        state.withLock { state in
            state.chunks.reduce(0) { $0 + $1.buffer.count }
        }
    }

    /// Sets the chunks to sort. Must be called within `withExclusiveAccess` for thread safety,
    /// or during initial setup before any sorting begins.
    func setChunks(_ chunks: [ChunkReference]) {
        state.withLock { state in
            state.chunks = chunks
            state.needsSort = !chunks.isEmpty
        }
        ensureSortLoopRunning()
    }

    /// Adds a chunk to the sort and patches the valid index buffer to include its splats.
    /// The new chunk's splats are appended unsorted; the background sort will re-sort on the next cycle.
    ///
    /// Must be called when no render references are held (i.e., inside withChunkAccess).
    func addChunkToSort(_ chunk: ChunkReference) throws {
        try state.withLock { state in
            state.chunks.append(chunk)
            state.chunkGeneration &+= 1
            state.needsSort = true
            try extendValidBufferWithNewChunk(chunk, state: &state)
        }
        ensureSortLoopRunning()
    }

    /// Removes a chunk from the sort and patches the valid index buffer to exclude its splats.
    /// Surviving entries are remapped to their new contiguous chunk indices.
    ///
    /// Must be called when no render references are held (i.e., inside withChunkAccess).
    ///
    /// - Parameters:
    ///   - removedChunkIndex: The chunk index being removed
    ///   - indexMapping: Maps old chunk index → new chunk index for all surviving chunks.
    func removeChunkFromSort(removedChunkIndex: UInt16,
                             indexMapping: [UInt16: UInt16]) throws {
        try state.withLock { state in
            state.chunks.removeAll { $0.chunkIndex == removedChunkIndex }
            // Remap surviving chunks' indices to match new contiguous layout
            for i in 0..<state.chunks.count {
                if let newIndex = indexMapping[state.chunks[i].chunkIndex] {
                    state.chunks[i].chunkIndex = newIndex
                }
            }
            state.chunkGeneration &+= 1
            state.needsSort = !state.chunks.isEmpty
            try removeChunkFromValidBuffer(removedChunkIndex: removedChunkIndex,
                                           indexMapping: indexMapping, state: &state)
        }
        ensureSortLoopRunning()
    }

    // MARK: - Index Buffer Patching (requires caller to hold state lock)

    /// Writes sequential (unsorted) indices for the given chunks into a free buffer and marks it valid.
    /// Used as a fallback when no existing valid buffer can be patched.
    ///
    /// Requires: caller holds the state lock.
    private func writeSequentialIndicesToFreeBuffer(for chunks: [ChunkReference],
                                                    state: inout State) throws {
        let totalSplatCount = chunks.reduce(0) { $0 + $1.buffer.count }
        guard totalSplatCount > 0 else { return }

        // Find a free buffer (not being sorted, refcount 0)
        guard let freeIndex = (0..<state.indexBuffers.count).first(where: {
            state.indexBuffers[$0].referenceCount == 0 && state.sortingBufferIndex != $0
        }) else { return }

        let buffer = state.indexBuffers[freeIndex].buffer
        try buffer.ensureCapacity(totalSplatCount)
        buffer.count = totalSplatCount

        var writePos = 0
        for chunk in chunks {
            for splatIndex in 0..<chunk.buffer.count {
                buffer.values[writePos] = ChunkedSplatIndex(
                    chunkIndex: chunk.chunkIndex,
                    splatIndex: UInt32(splatIndex)
                )
                writePos += 1
            }
        }

        state.indexBuffers[freeIndex].isValid = true
        state.mostRecentValidBufferIndex = freeIndex
    }

    /// Extends the current valid index buffer with unsorted entries for a newly-added chunk.
    /// Falls back to writing sequential indices for all chunks if no valid buffer exists.
    ///
    /// Requires: caller holds the state lock.
    private func extendValidBufferWithNewChunk(_ chunk: ChunkReference,
                                               state: inout State) throws {
        guard let validIndex = state.mostRecentValidBufferIndex,
              state.indexBuffers[validIndex].isValid,
              state.sortingBufferIndex != validIndex else {
            try writeSequentialIndicesToFreeBuffer(for: state.chunks, state: &state)
            return
        }

        let buffer = state.indexBuffers[validIndex].buffer
        let existingCount = buffer.count
        let newTotal = existingCount + chunk.buffer.count

        try buffer.ensureCapacity(newTotal)

        for splatIndex in 0..<chunk.buffer.count {
            buffer.values[existingCount + splatIndex] = ChunkedSplatIndex(
                chunkIndex: chunk.chunkIndex,
                splatIndex: UInt32(splatIndex)
            )
        }
        buffer.count = newTotal
    }

    /// Removes entries for a deleted chunk from the valid index buffer and remaps surviving
    /// chunk indices to their new contiguous values. Single pass, O(n).
    /// Falls back to writing sequential indices for remaining chunks if no valid buffer exists.
    ///
    /// Requires: caller holds the state lock.
    private func removeChunkFromValidBuffer(removedChunkIndex: UInt16,
                                            indexMapping: [UInt16: UInt16],
                                            state: inout State) throws {
        guard let validIndex = state.mostRecentValidBufferIndex,
              state.indexBuffers[validIndex].isValid,
              state.sortingBufferIndex != validIndex else {
            if !state.chunks.isEmpty {
                try writeSequentialIndicesToFreeBuffer(for: state.chunks, state: &state)
            }
            return
        }

        let buffer = state.indexBuffers[validIndex].buffer

        var writePos = 0
        for readPos in 0..<buffer.count {
            let entry = buffer.values[readPos]
            if entry.chunkIndex != removedChunkIndex,
               let newIndex = indexMapping[entry.chunkIndex] {
                buffer.values[writePos] = ChunkedSplatIndex(
                    chunkIndex: newIndex,
                    splatIndex: entry.splatIndex
                )
                writePos += 1
            }
        }
        buffer.count = writePos

        if writePos == 0 {
            state.indexBuffers[validIndex].isValid = false
            state.mostRecentValidBufferIndex = nil
        }
    }

    // MARK: - Camera Pose Updates

    /// Updates the camera pose, triggering a new sort if needed.
    func updateCameraPose(position: SIMD3<Float>, forward: SIMD3<Float>,
                          viewMatrix: float4x4? = nil, projectionMatrix: float4x4? = nil) {
        state.withLock { state in
            state.cameraPose = CameraPose(position: position, forward: forward,
                                          viewMatrix: viewMatrix, projectionMatrix: projectionMatrix)
            state.needsSort = true
        }
        ensureSortLoopRunning()
    }

    // MARK: - Index Buffer Access (Scoped - Preferred)

    /// Provides scoped access to sorted index buffer. Preferred over explicit obtain/release.
    /// Suspends until a buffer is available. Does nothing if the task is cancelled.
    /// - Parameter body: Closure that receives the sorted index buffer
    func withSortedIndices(_ body: (MetalBuffer<ChunkedSplatIndex>) throws -> Void) async rethrows {
        guard let buffer = await obtainSortedIndices() else { return }
        defer { releaseSortedIndices(buffer) }
        try body(buffer)
    }

    // MARK: - Index Buffer Access (Explicit)

    /// Obtains a reference to the current sorted index buffer.
    /// Suspends until a buffer is available. Returns nil if the task is cancelled.
    /// Caller must call `releaseSortedIndices` when done if a buffer is returned.
    func obtainSortedIndices() async -> MetalBuffer<ChunkedSplatIndex>? {
        while !Task.isCancelled {
            if let buffer = tryObtainSortedIndices() {
                return buffer
            }

            // No valid buffer available, wait and try again
            try? await Task.sleep(nanoseconds: Self.pollIntervalNanoseconds)
        }
        return nil
    }

    /// Attempts to obtain a reference to the current sorted index buffer without waiting.
    /// Returns nil immediately if no valid buffer is available.
    /// Caller must call `releaseSortedIndices` when done if a buffer is returned.
    func tryObtainSortedIndices() -> MetalBuffer<ChunkedSplatIndex>? {
        state.withLock { state -> MetalBuffer<ChunkedSplatIndex>? in
            // Don't provide buffers during exclusive access
            guard !state.hasExclusiveAccess else { return nil }

            // Find a valid buffer
            guard let validIndex = state.mostRecentValidBufferIndex,
                  state.indexBuffers[validIndex].isValid else {
                return nil
            }

            // Never hand out a buffer while a sort pass is writing into it.
            guard state.sortingBufferIndex != validIndex else {
                return nil
            }

            // Increment reference count and return
            state.indexBuffers[validIndex].referenceCount += 1
            return state.indexBuffers[validIndex].buffer
        }
    }

    /// Releases a previously obtained index buffer reference.
    /// - Parameter buffer: The buffer returned from `obtainSortedIndices`
    func releaseSortedIndices(_ buffer: MetalBuffer<ChunkedSplatIndex>) {
        state.withLock { state in
            guard let index = state.indexBuffers.firstIndex(where: { $0.buffer === buffer }) else {
                assertionFailure("Released buffer not found in index buffers")
                return
            }
            assert(state.indexBuffers[index].referenceCount > 0, "Reference count underflow")
            state.indexBuffers[index].referenceCount -= 1
        }
    }

    /// Invalidates all index buffers synchronously.
    /// Use this when chunk contents have been reordered in place.
    /// Any unreleased references become stale - callers should release them promptly.
    func invalidateAllBuffers() {
        state.withLock { state in
            for i in 0..<state.indexBuffers.count {
                state.indexBuffers[i].isValid = false
            }
            state.mostRecentValidBufferIndex = nil
            state.needsSort = true
        }
    }

    // MARK: - Sort Completion Handlers

    /// Registers a one-shot handler to be called after the next successful sort completes.
    /// If a sort is invalidated, the handler carries over to the next successful sort.
    /// Handlers are called outside the state lock on the sort background thread.
    func addSortCompletionHandler(_ handler: @escaping @Sendable () -> Void) {
        state.withLock { state in
            state.pendingSortCompletionHandlers.append(handler)
        }
        ensureSortLoopRunning()
    }

    // MARK: - Exclusive Access for Chunk Updates

    /// Provides exclusive access to update chunks.
    /// - Parameter invalidateIndexBuffers: If true (default), waits for all buffer references to be
    ///   released and marks all buffers invalid. If false, allows existing references to continue.
    /// - Parameter body: Closure to execute with exclusive access
    func withExclusiveAccess(invalidateIndexBuffers: Bool = true,
                             _ body: () async throws -> Void) async rethrows {
        // 1. Wait until not reading chunks (phase 1 of sort)
        while !Task.isCancelled {
            let canProceed = state.withLock { state -> Bool in
                if state.isReadingChunks {
                    return false
                }
                // Mark exclusive access
                state.hasExclusiveAccess = true
                if invalidateIndexBuffers {
                    state.pendingInvalidation = true
                }
                return true
            }

            if canProceed {
                break
            }

            try? await Task.sleep(nanoseconds: Self.pollIntervalNanoseconds)
        }

        defer {
            state.withLock { state in
                state.hasExclusiveAccess = false
                state.pendingInvalidation = false
            }
        }

        // 2. If invalidating, wait for all references to be released
        if invalidateIndexBuffers {
            while !Task.isCancelled {
                let allReleased = state.withLock { state -> Bool in
                    state.indexBuffers.allSatisfy { $0.referenceCount == 0 }
                }

                if allReleased {
                    // Mark all buffers invalid
                    state.withLock { state in
                        for i in 0..<state.indexBuffers.count {
                            state.indexBuffers[i].isValid = false
                        }
                        state.mostRecentValidBufferIndex = nil
                    }
                    break
                }

                try? await Task.sleep(nanoseconds: Self.pollIntervalNanoseconds)
            }
        }

        // 3. Execute body
        try await body()

        // 4. Trigger sort if chunks exist
        let shouldTriggerSort = state.withLock { state -> Bool in
            state.needsSort = !state.chunks.isEmpty
            return state.needsSort
        }

        if shouldTriggerSort {
            ensureSortLoopRunning()
        }
    }

    // MARK: - Sort Loop

    private func ensureSortLoopRunning() {
        let shouldStart = state.withLock { state -> Bool in
            if state.sortLoopRunning {
                return false
            }
            state.sortLoopRunning = true
            return true
        }

        if shouldStart {
            Task.detached(priority: .high) { [weak self] in
                await self?.sortLoop()
            }
        }
    }

    private func sortLoop() async {
        defer {
            state.withLock { state in
                state.sortLoopRunning = false
            }
        }

        while !Task.isCancelled {
            // Check if we need to sort
            let sortParams = state.withLock { state -> (chunks: [ChunkReference], pose: CameraPose, bufferIndex: Int, chunkGeneration: UInt64)? in
                // Don't sort during exclusive access
                guard !state.hasExclusiveAccess else { return nil }

                // Check if sort is needed
                guard state.needsSort,
                      !state.chunks.isEmpty else {
                    return nil
                }
                let pose = state.cameraPose

                // Use a free staging buffer with refcount 0 that is not the currently
                // published valid buffer.
                guard let bufferIndex = state.indexBuffers.indices.first(where: { index in
                    guard state.indexBuffers[index].referenceCount == 0 else {
                        return false
                    }
                    if let mostRecent = state.mostRecentValidBufferIndex, index == mostRecent {
                        return false
                    }
                    return true
                }) else {
                    return nil
                }

                // Mark that we're starting a sort
                state.sortingBufferIndex = bufferIndex
                state.isReadingChunks = true
                state.needsSort = false

                return (state.chunks, pose, bufferIndex, state.chunkGeneration)
            }

            guard let params = sortParams else {
                // Nothing to sort or no buffer available, check if we should exit or wait
                let shouldExit = state.withLock { state -> Bool in
                    !state.needsSort && state.chunks.isEmpty
                }

                if shouldExit {
                    return
                }

                try? await Task.sleep(nanoseconds: Self.pollIntervalNanoseconds)
                continue
            }

            // Perform the sort
            await performSort(
                chunks: params.chunks,
                cameraPose: params.pose,
                targetBufferIndex: params.bufferIndex,
                chunkGeneration: params.chunkGeneration
            )
        }
    }

    // MARK: - Packed Key Helpers

    /// Converts a Float to a sortable UInt32 (ascending UInt32 ↔ ascending Float).
    @inline(__always)
    private static func flipFloat(_ f: Float) -> UInt32 {
        let u = f.bitPattern
        let mask: UInt32 = (u & 0x8000_0000 != 0) ? 0xFFFF_FFFF : 0x8000_0000
        return u ^ mask
    }

    /// Packs (importance, flatIndex) into UInt64 for descending importance sort.
    /// Higher importance → higher UInt64 value → ascending sort puts lowest first,
    /// so we use nth_element to partition the *largest* values.
    @inline(__always)
    private static func packImportanceKey(importance: Float, flatIndex: UInt32) -> UInt64 {
        let bits = UInt64(flipFloat(importance))
        return (bits << 32) | UInt64(flatIndex)
    }

    /// Packs (depth, flatIndex) into UInt64 for back-to-front sort (descending depth).
    /// We invert the sortable depth bits so ascending UInt64 sort == far-first order.
    @inline(__always)
    private static func packDepthKey(depth: Float, flatIndex: UInt32) -> UInt64 {
        let bits = UInt64(~flipFloat(depth))
        return (bits << 32) | UInt64(flatIndex)
    }

    /// Extracts the flat index from a packed key.
    @inline(__always)
    private static func unpackFlatIndex(_ key: UInt64) -> UInt32 {
        UInt32(truncatingIfNeeded: key)
    }

    /// Ensures the packed key buffers can hold at least `capacity` elements.
    private func ensureSortKeyCapacity(_ capacity: Int) {
        guard capacity > sortKeyCapacity else { return }
        // Free old buffers
        sortKeysImportance?.baseAddress?.deallocate()
        sortKeysDepth?.baseAddress?.deallocate()
        sortKeysTemp?.baseAddress?.deallocate()

        let ptrI = UnsafeMutablePointer<UInt64>.allocate(capacity: capacity)
        let ptrD = UnsafeMutablePointer<UInt64>.allocate(capacity: capacity)
        let ptrT = UnsafeMutablePointer<UInt64>.allocate(capacity: capacity)
        sortKeysImportance = UnsafeMutableBufferPointer(start: ptrI, count: capacity)
        sortKeysDepth = UnsafeMutableBufferPointer(start: ptrD, count: capacity)
        sortKeysTemp = UnsafeMutableBufferPointer(start: ptrT, count: capacity)
        sortKeyCapacity = capacity
    }

    deinit {
        sortKeysImportance?.baseAddress?.deallocate()
        sortKeysDepth?.baseAddress?.deallocate()
        sortKeysTemp?.baseAddress?.deallocate()
    }

    // MARK: - Sort Implementation

    private func performSort(
        chunks: [ChunkReference],
        cameraPose: CameraPose,
        targetBufferIndex: Int,
        chunkGeneration: UInt64
    ) async {
        let startTime = Date()
        onSortStart?()

        // Calculate total splat count across all chunks
        let totalSplatCount = chunks.reduce(0) { $0 + $1.buffer.count }
        let targetBuffer = state.withLock { $0.indexBuffers[targetBufferIndex].buffer }

        // Ensure packed key buffers and mapping arrays are large enough
        ensureSortKeyCapacity(totalSplatCount)
        if chunkIndices.count != totalSplatCount {
            chunkIndices = Array(repeating: 0, count: totalSplatCount)
            splatIndices = Array(repeating: 0, count: totalSplatCount)
        }

        guard let importanceKeys = sortKeysImportance?.baseAddress,
              let depthKeys = sortKeysDepth?.baseAddress,
              sortKeysTemp != nil else { return }

        // Phase 1: Read splat positions from all chunks, compute depth + importance,
        // pack into UInt64 keys for C++ sort.
        let hasMatrices = cameraPose.viewMatrix != nil && cameraPose.projectionMatrix != nil
        if hasMatrices {
            sortCountWithMatrices += 1
        }
        let doFrustumCull = hasMatrices && sortCountWithMatrices > Self.frustumCullingWarmupSorts
        let viewMat = cameraPose.viewMatrix ?? .init(diagonal: .one)
        let projMat = cameraPose.projectionMatrix ?? .init(diagonal: .one)
        let margin: Float = 2.0
        let sortByDistance = SplatRenderer.Constants.sortByDistance

        var visibleCount = 0

        for chunk in chunks {
            for i in 0..<chunk.buffer.count {
                let splat = chunk.buffer.values[i]
                let position = splat.position.simd

                if doFrustumCull {
                    let viewPos = viewMat * SIMD4<Float>(position.x, position.y, position.z, 1)
                    let clipPos = projMat * viewPos
                    let w = clipPos.w
                    if w <= 0 ||
                       clipPos.z < 0 || clipPos.z > w ||
                       clipPos.x < -margin * w || clipPos.x > margin * w ||
                       clipPos.y < -margin * w || clipPos.y > margin * w {
                        continue
                    }
                }

                let distSq = (position - cameraPose.position).lengthSquared
                let depth = sortByDistance ? distSq : dot(position, cameraPose.forward)
                // Screen-space importance: opacity × projected_size²
                // covTrace ≈ s_x² + s_y² + s_z² (size²), so covTrace/distSq ≈ projected_size²
                let covTrace = Float(splat.covA.x) + Float(splat.covB.x) + Float(splat.covB.z)
                let importance = Float(splat.colorSH0.a) * covTrace / max(distSq, 0.01)

                // Store mapping for later index buffer write
                chunkIndices[visibleCount] = chunk.chunkIndex
                splatIndices[visibleCount] = UInt32(i)

                // Pack importance key (for nth_element partitioning)
                importanceKeys[visibleCount] = Self.packImportanceKey(importance: importance, flatIndex: UInt32(visibleCount))
                // Pack depth key (for back-to-front sort)
                depthKeys[visibleCount] = Self.packDepthKey(depth: depth, flatIndex: UInt32(visibleCount))

                visibleCount += 1
            }
        }

        // Safety fallback: if frustum culling removed ALL splats but we have data,
        // the matrices are likely invalid. Redo without culling.
        if visibleCount == 0 && totalSplatCount > 0 && doFrustumCull && !frustumCullingReady {
            visibleCount = 0
            for chunk in chunks {
                for i in 0..<chunk.buffer.count {
                    let splat = chunk.buffer.values[i]
                    let position = splat.position.simd
                    let distSq = (position - cameraPose.position).lengthSquared
                    let depth = sortByDistance ? distSq : dot(position, cameraPose.forward)
                    let covTrace = Float(splat.covA.x) + Float(splat.covB.x) + Float(splat.covB.z)
                    let importance = Float(splat.colorSH0.a) * covTrace / max(distSq, 0.01)

                    chunkIndices[visibleCount] = chunk.chunkIndex
                    splatIndices[visibleCount] = UInt32(i)
                    importanceKeys[visibleCount] = Self.packImportanceKey(importance: importance, flatIndex: UInt32(visibleCount))
                    depthKeys[visibleCount] = Self.packDepthKey(depth: depth, flatIndex: UInt32(visibleCount))
                    visibleCount += 1
                }
            }
        } else if visibleCount > 0 && doFrustumCull && !frustumCullingReady {
            let visibleRatio = Float(visibleCount) / Float(max(totalSplatCount, 1))
            if visibleRatio >= Self.frustumCullingMinVisibleRatio {
                frustumCullingReady = true
            }
        }

        // Done reading chunks
        state.withLock { state in
            state.isReadingChunks = false
        }

        // Phase 1.5: Importance capping using C++ nth_element — O(n) partition.
        // Selects top maxRenderCount by importance without full sort.
        // Snapshot maxRenderCount once to avoid race with render thread changing it mid-sort.
        let capCount = maxRenderCount
        var renderCount = visibleCount
        if visibleCount > capCount {
            // nth_element partitions so that keys[k] is what would be at position k in sorted order.
            // We want the LARGEST importance values. Since packImportanceKey puts higher importance
            // at higher UInt64 values, ascending nth_element at position (n - capCount)
            // puts the top capCount values at indices [n-capCount ..< n].
            let pivotIndex = visibleCount - capCount
            sb_nth_element_u64(importanceKeys, visibleCount, pivotIndex)
            // The top capCount are now in importanceKeys[pivotIndex..<visibleCount].
            renderCount = capCount

            // Gather depth keys for selected splats into temp buffer to avoid aliasing
            // (depthKeys[i] and depthKeys[flatIdx] may overlap).
            let tempKeys = sortKeysTemp!.baseAddress!
            for i in 0..<renderCount {
                let flatIdx = Self.unpackFlatIndex(importanceKeys[pivotIndex + i])
                tempKeys[i] = depthKeys[Int(flatIdx)]
            }
            // Copy back to depthKeys for Phase 2 sort
            depthKeys.update(from: tempKeys, count: renderCount)
        }

        // Phase 2: Sort selected splats by depth using C++ std::sort — O(k log k).
        // Ascending UInt64 sort with inverted depth bits == back-to-front (far first).
        sb_sort_u64(depthKeys, renderCount)

        // Phase 3: Write sorted indices to buffer
        do {
            try targetBuffer.ensureCapacity(renderCount)
            targetBuffer.count = renderCount
            for i in 0..<renderCount {
                let flatIdx = Int(Self.unpackFlatIndex(depthKeys[i]))
                targetBuffer.values[i] = ChunkedSplatIndex(
                    chunkIndex: chunkIndices[flatIdx],
                    splatIndex: splatIndices[flatIdx]
                )
            }
        } catch {
            state.withLock { state in
                state.sortingBufferIndex = nil
            }
            return
        }

        // Phase 4: Mark buffer as valid (unless invalidation was requested or chunks changed)
        let (wasInvalidated, completionHandlers) = state.withLock { state -> (Bool, [@Sendable () -> Void]) in
            state.sortingBufferIndex = nil

            if state.pendingInvalidation || state.chunkGeneration != chunkGeneration {
                return (true, [])
            }

            state.indexBuffers[targetBufferIndex].isValid = true
            state.mostRecentValidBufferIndex = targetBufferIndex

            let handlers = state.pendingSortCompletionHandlers
            state.pendingSortCompletionHandlers.removeAll()
            return (false, handlers)
        }

        if !wasInvalidated {
            let duration = -startTime.timeIntervalSinceNow
            onSortComplete?(duration, renderCount, totalSplatCount)

            for handler in completionHandlers {
                handler()
            }
        }
    }
}

// MARK: - Private Extensions

private extension MTLPackedFloat3 {
    var simd: SIMD3<Float> {
        SIMD3(x: x, y: y, z: z)
    }
}

private extension SIMD3 where Scalar == Float {
    var lengthSquared: Float {
        x * x + y * y + z * z
    }
}
