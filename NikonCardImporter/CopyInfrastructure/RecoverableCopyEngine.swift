import CryptoKit
import Foundation

enum CopyFailurePoint: Equatable, Sendable { case sourceRead, destinationWrite, verification }

protocol CopyFailureInjecting: Sendable {
    func shouldFail(at point: CopyFailurePoint, copiedBytes: Int64) -> Bool
}

struct NoCopyFailures: CopyFailureInjecting {
    func shouldFail(at point: CopyFailurePoint, copiedBytes: Int64) -> Bool { false }
}

protocol DestinationCapacityChecking: Sendable {
    func availableBytes(at url: URL) throws -> Int64
}

struct SystemDestinationCapacityChecker: DestinationCapacityChecking {
    func availableBytes(at url: URL) throws -> Int64 {
        var candidate = url
        while !FileManager.default.fileExists(atPath: candidate.path), candidate.path != "/" {
            candidate.deleteLastPathComponent()
        }
        let values = try candidate.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
        return values.volumeAvailableCapacityForImportantUsage ?? 0
    }
}

actor CopyControl {
    enum Action { case running, pause, cancel }
    private var action: Action = .running
    func requestPause() { action = .pause }
    func requestCancel() { action = .cancel }
    func resume() { action = .running }
    func currentAction() -> Action { action }
}

enum CopyRunResult: Hashable, Sendable {
    case completed(CopySessionRecord)
    case paused(CopySessionRecord, CopyInterruptionReason)
    case recoverable(CopySessionRecord, CopyInterruptionReason)
}

actor RecoverableCopyEngine {
    private let persistence: any CopyStatePersisting
    private let capacityChecker: any DestinationCapacityChecking
    private let failureInjector: any CopyFailureInjecting
    private let checksumCalculator: any FileChecksumCalculating
    private let fileManager: FileManager
    private let chunkSize: Int

    init(
        persistence: any CopyStatePersisting,
        capacityChecker: any DestinationCapacityChecking = SystemDestinationCapacityChecker(),
        failureInjector: any CopyFailureInjecting = NoCopyFailures(),
        checksumCalculator: any FileChecksumCalculating = SHA256ChecksumCalculator(),
        fileManager: FileManager = .default,
        chunkSize: Int = 4 * 1_048_576
    ) {
        self.persistence = persistence
        self.capacityChecker = capacityChecker
        self.failureInjector = failureInjector
        self.checksumCalculator = checksumCalculator
        self.fileManager = fileManager
        self.chunkSize = max(1, chunkSize)
    }

    func start(
        plan: ImportPlan,
        control: CopyControl,
        progress: @escaping @Sendable (CopyProgress) async -> Void
    ) async throws -> CopyRunResult {
        guard !plan.copyItems.isEmpty, let destination = plan.destinationPreview else {
            throw CopyInterruptionReason.destinationWriteFailure
        }
        guard try capacityChecker.availableBytes(at: destination) >= plan.requiredBytes else {
            throw CopyInterruptionReason.insufficientSpace
        }
        guard !fileManager.fileExists(atPath: destination.path) else {
            throw CopyInterruptionReason.destinationCollision
        }
        try fileManager.createDirectory(at: destination, withIntermediateDirectories: true)
        let session = try await persistence.createSession(for: plan, destination: destination)
        return try await run(session: session, control: control, progress: progress)
    }

    func resume(
        sessionID: String,
        sourceVolume: MountedVolume,
        control: CopyControl,
        progress: @escaping @Sendable (CopyProgress) async -> Void
    ) async throws -> CopyRunResult {
        guard let session = try await persistence.loadSession(id: sessionID),
              session.sourceVolumeID == sourceVolume.id,
              try sourceIsAvailable(for: session, on: sourceVolume) else {
            throw CopyInterruptionReason.sourceMismatch
        }
        await control.resume()
        return try await run(session: session, control: control, progress: progress)
    }

    func discard(_ session: CopySessionRecord) async throws {
        for attempt in session.attempts where attempt.status == .recoverable || attempt.status == .failed || attempt.status == .planned || attempt.status == .copying {
            if fileManager.fileExists(atPath: attempt.partialURL.path) {
                try fileManager.removeItem(at: attempt.partialURL)
            }
        }
        try await persistence.discardSession(id: session.id)
    }

    func recoverableSessions() async throws -> [CopySessionRecord] {
        try await persistence.loadRecoverableSessions()
    }

    private func run(
        session: CopySessionRecord,
        control: CopyControl,
        progress: @escaping @Sendable (CopyProgress) async -> Void
    ) async throws -> CopyRunResult {
        try await persistence.transitionSession(id: session.id, status: .copying)
        let totalBytes = session.attempts.reduce(Int64(0)) { $0 + $1.item.file.byteCount }
        var aggregateBytes = session.attempts.reduce(Int64(0)) { $0 + $1.copiedBytes }
        var completed = session.attempts.count { $0.status == .complete || $0.status == .metadataPending || $0.status == .copyVerified }
        var failed = 0

        for attempt in session.attempts where attempt.status != .complete && attempt.status != .metadataPending && attempt.status != .copyVerified {
            do {
                let copiedBefore = attempt.copiedBytes
                let completedSnapshot = completed
                let failedSnapshot = failed
                let aggregateSnapshot = aggregateBytes
                let copied = try await copy(attempt: attempt, volumeID: session.sourceVolumeID, control: control) { fileBytes in
                    await progress(CopyProgress(currentFile: attempt.item.file.dcimRelativePath, currentFileBytes: fileBytes, currentFileTotalBytes: attempt.item.file.byteCount, completedFiles: completedSnapshot, skippedFiles: session.skippedFiles, failedFiles: failedSnapshot, copiedBytes: aggregateSnapshot - copiedBefore + fileBytes, totalBytes: totalBytes))
                }
                aggregateBytes = aggregateBytes - copiedBefore + copied
                completed += 1
                await progress(CopyProgress(currentFile: attempt.item.file.dcimRelativePath, currentFileBytes: copied, currentFileTotalBytes: attempt.item.file.byteCount, completedFiles: completed, skippedFiles: session.skippedFiles, failedFiles: failed, copiedBytes: aggregateBytes, totalBytes: totalBytes))
            } catch let reason as CopyInterruptionReason {
                failed += reason == .paused || reason == .cancelled ? 0 : 1
                let status: ImportAttemptStatus = reason == .destinationCollision ? .failed : .recoverable
                try await persistence.transitionAttempt(id: attempt.id, status: status, checksum: nil, error: reason)
                try await persistence.transitionSession(id: session.id, status: reason == .paused ? .paused : .recoverable)
                let updated = try await persistence.loadSession(id: session.id) ?? session
                return reason == .paused ? .paused(updated, reason) : .recoverable(updated, reason)
            }
        }

        let updated = try await persistence.loadSession(id: session.id) ?? session
        let awaitingMetadata = updated.attempts.contains { $0.status == .metadataPending || $0.status == .copyVerified }
        try await persistence.transitionSession(id: session.id, status: awaitingMetadata ? .awaitingMetadata : .completed)
        let final = try await persistence.loadSession(id: session.id) ?? updated
        return .completed(final)
    }

    private func copy(
        attempt: CopyAttemptRecord,
        volumeID: String,
        control: CopyControl,
        progress: @escaping @Sendable (Int64) async -> Void
    ) async throws -> Int64 {
        let source = attempt.item.file.sourceURL
        let fingerprint = try sourceFingerprint(for: attempt.item.file, volumeID: volumeID)
        let checkpoint = try await persistence.loadCheckpoint(attemptID: attempt.id)
        var copiedBytes = checkpoint?.copiedBytes ?? 0

        if let checkpoint {
            guard checkpoint.sourceFingerprint == fingerprint,
                  checkpoint.expectedBytes == attempt.item.file.byteCount,
                  fileManager.fileExists(atPath: checkpoint.partialURL.path),
                  try fileSize(checkpoint.partialURL) == checkpoint.copiedBytes else {
                throw CopyInterruptionReason.sourceMismatch
            }
        }
        guard !fileManager.fileExists(atPath: attempt.destinationURL.path) else {
            throw CopyInterruptionReason.destinationCollision
        }
        try fileManager.createDirectory(at: attempt.destinationURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        if !fileManager.fileExists(atPath: attempt.partialURL.path) {
            guard fileManager.createFile(atPath: attempt.partialURL.path, contents: nil) else {
                throw CopyInterruptionReason.destinationWriteFailure
            }
        }

        let sourceHandle: FileHandle
        let destinationHandle: FileHandle
        do { sourceHandle = try FileHandle(forReadingFrom: source) } catch { throw CopyInterruptionReason.sourceReadFailure }
        do { destinationHandle = try FileHandle(forWritingTo: attempt.partialURL) } catch { try? sourceHandle.close(); throw CopyInterruptionReason.destinationWriteFailure }
        defer { try? sourceHandle.close(); try? destinationHandle.close() }
        try destinationHandle.truncate(atOffset: UInt64(copiedBytes))
        try sourceHandle.seek(toOffset: UInt64(copiedBytes))
        try destinationHandle.seek(toOffset: UInt64(copiedBytes))

        while copiedBytes < attempt.item.file.byteCount {
            if failureInjector.shouldFail(at: .sourceRead, copiedBytes: copiedBytes) { throw CopyInterruptionReason.sourceReadFailure }
            let data: Data
            do { data = try sourceHandle.read(upToCount: min(chunkSize, Int(attempt.item.file.byteCount - copiedBytes))) ?? Data() } catch { throw CopyInterruptionReason.sourceReadFailure }
            guard !data.isEmpty else { throw CopyInterruptionReason.sourceReadFailure }
            if failureInjector.shouldFail(at: .destinationWrite, copiedBytes: copiedBytes) { throw CopyInterruptionReason.destinationWriteFailure }
            do { try destinationHandle.write(contentsOf: data); try destinationHandle.synchronize() } catch { throw CopyInterruptionReason.destinationWriteFailure }
            copiedBytes += Int64(data.count)
            try await persistence.saveCheckpoint(CopyCheckpoint(attemptID: attempt.id, copiedBytes: copiedBytes, expectedBytes: attempt.item.file.byteCount, sourceFingerprint: fingerprint, partialURL: attempt.partialURL))
            await progress(copiedBytes)

            switch await control.currentAction() {
            case .running: break
            case .pause: throw CopyInterruptionReason.paused
            case .cancel: throw CopyInterruptionReason.cancelled
            }
        }

        try destinationHandle.synchronize()
        try sourceHandle.close()
        try destinationHandle.close()
        guard try fileSize(attempt.partialURL) == attempt.item.file.byteCount else {
            throw CopyInterruptionReason.checksumMismatch
        }
        let sourceChecksum = try await checksumCalculator.sha256(of: source)
        let destinationChecksum = try await checksumCalculator.sha256(of: attempt.partialURL)
        guard !failureInjector.shouldFail(at: .verification, copiedBytes: copiedBytes), sourceChecksum == destinationChecksum else {
            throw CopyInterruptionReason.checksumMismatch
        }
        do { try fileManager.moveItem(at: attempt.partialURL, to: attempt.destinationURL) } catch { throw CopyInterruptionReason.destinationCollision }
        let needsMetadata = attempt.item.file.fileType.caseInsensitiveCompare("NEF") == .orderedSame
        try await persistence.transitionAttempt(id: attempt.id, status: needsMetadata ? .copyVerified : .complete, checksum: sourceChecksum, error: nil)
        return copiedBytes
    }

    private func sourceFingerprint(for file: ScannedFile, volumeID: String) throws -> String {
        let values = try file.sourceURL.resourceValues(forKeys: [.contentModificationDateKey])
        return "\(volumeID)|\(file.dcimRelativePath)|\(file.byteCount)|\(values.contentModificationDate?.timeIntervalSince1970 ?? 0)"
    }

    private func sourceIsAvailable(for session: CopySessionRecord, on volume: MountedVolume) throws -> Bool {
        let dcim = volume.mountURL.appendingPathComponent("DCIM", isDirectory: true).standardizedFileURL
        var isDirectory: ObjCBool = false
        guard fileManager.fileExists(atPath: dcim.path, isDirectory: &isDirectory), isDirectory.boolValue else { return false }
        let dcimPrefix = dcim.path.hasSuffix("/") ? dcim.path : dcim.path + "/"
        for attempt in session.attempts where attempt.status != .complete && attempt.status != .copyVerified && attempt.status != .metadataPending {
            let source = attempt.item.file.sourceURL.standardizedFileURL
            guard source.path.hasPrefix(dcimPrefix),
                  fileManager.fileExists(atPath: source.path),
                  try fileSize(source) == attempt.item.file.byteCount else { return false }
        }
        return true
    }

    private func fileSize(_ url: URL) throws -> Int64 {
        Int64(try url.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0)
    }
}
