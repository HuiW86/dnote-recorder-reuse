// Process-wide mutual exclusion around FluidAudio's global `ModelHub.offlineMode` (and registry
// configuration). Only `SpeakerModelDownload.swift` may enable network access; every offline load
// and run keeps `offlineMode` on and cannot overlap with a download.

import FluidAudio
import Foundation

actor FluidAudioGate {
    static let shared = FluidAudioGate()

    static var isOfflineMode: Bool {
        ModelHub.offlineMode
    }

    private struct Waiter {
        let id: UUID
        let continuation: CheckedContinuation<Void, Error>
    }

    private var isLocked = false
    private var waiters: [Waiter] = []

    var waiterCount: Int {
        waiters.count
    }

    /// Runs an offline FluidAudio operation exclusively with `ModelHub.offlineMode` forced on.
    func withOfflineAccess<T: Sendable>(
        _ operation: @Sendable () async throws -> T
    ) async throws -> T {
        try await withExclusiveAccess(prepare: {
            ModelHub.offlineMode = true
        }, operation: operation)
    }

    /// Serializes process-wide access to FluidAudio's global mode state without blocking any thread.
    /// Always restores `ModelHub.offlineMode = true` before handing the gate to the next waiter,
    /// including when `operation` throws or the task is cancelled.
    func withExclusiveAccess<T: Sendable>(
        prepare: @Sendable () -> Void,
        operation: @Sendable () async throws -> T
    ) async throws -> T {
        try await acquire()
        defer {
            ModelHub.offlineMode = true
            release()
        }
        try Task.checkCancellation()
        prepare()
        return try await operation()
    }

    private func acquire() async throws {
        try Task.checkCancellation()
        if !isLocked {
            isLocked = true
            return
        }
        let id = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                if Task.isCancelled {
                    continuation.resume(throwing: CancellationError())
                } else if !isLocked {
                    isLocked = true
                    continuation.resume()
                } else {
                    waiters.append(Waiter(id: id, continuation: continuation))
                }
            }
        } onCancel: {
            Task { await self.cancelWaiter(id: id) }
        }
    }

    private func cancelWaiter(id: UUID) {
        guard let index = waiters.firstIndex(where: { $0.id == id }) else { return }
        let waiter = waiters.remove(at: index)
        waiter.continuation.resume(throwing: CancellationError())
    }

    private func release() {
        if !waiters.isEmpty {
            let next = waiters.removeFirst()
            next.continuation.resume()
        } else {
            isLocked = false
        }
    }
}
