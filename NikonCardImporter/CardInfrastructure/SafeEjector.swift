import DiskArbitration
import Foundation

protocol DiskArbitrationServicing: Sendable {
    func unmountAndEject(volume: MountedVolume) async throws -> EjectExecution
}

actor SafeEjector: SafeEjecting {
    private let volumes: any MountedVolumeProviding
    private let diskArbitration: any DiskArbitrationServicing

    init(volumes: any MountedVolumeProviding = SystemMountedVolumeProvider(), diskArbitration: any DiskArbitrationServicing = DiskArbitrationService()) {
        self.volumes = volumes
        self.diskArbitration = diskArbitration
    }

    func eject(_ expected: MountedVolume) async throws -> EjectExecution {
        guard !expected.mountURL.path.isEmpty, expected.mountURL.path != ".", expected.mountURL.path != "/" else {
            throw SafeEjectError.volumeMismatch("No trustworthy source mount path was recorded for this import.")
        }
        let mounted = try volumes.mountedVolumes()
        guard let exact = mounted.first(where: { $0.id == expected.id }) else {
            if mounted.contains(where: { $0.mountURL.standardizedFileURL == expected.mountURL.standardizedFileURL || $0.name == expected.name }) {
                throw SafeEjectError.volumeMismatch("The mounted volume does not match card identity \(expected.id).")
            }
            return EjectExecution(unmountResult: .alreadyRemoved, ejectResult: .alreadyRemoved, deviceEvidence: nil)
        }
        guard exact.mountURL.standardizedFileURL == expected.mountURL.standardizedFileURL else {
            throw SafeEjectError.volumeMismatch("The matching volume identity is mounted at a different path.")
        }
        return try await diskArbitration.unmountAndEject(volume: exact)
    }
}

protocol DiskArbitrationCallbackDriving: AnyObject, Sendable {
    var deviceEvidence: String? { get }
    func beginUnmount(_ completion: @escaping @Sendable (Result<Void, SafeEjectError>) -> Void)
    func beginEject(_ completion: @escaping @Sendable (Result<Void, SafeEjectError>) -> Void)
    func invalidate()
}

protocol DiskArbitrationDriverMaking: Sendable {
    func makeDriver(volume: MountedVolume) throws -> any DiskArbitrationCallbackDriving
}

final class DiskArbitrationService: @unchecked Sendable, DiskArbitrationServicing {
    private let timeout: Duration
    private let factory: any DiskArbitrationDriverMaking

    init(timeout: Duration = .seconds(20), factory: any DiskArbitrationDriverMaking = SystemDiskArbitrationDriverFactory()) {
        self.timeout = timeout
        self.factory = factory
    }

    func unmountAndEject(volume: MountedVolume) async throws -> EjectExecution {
        let operation = try DiskArbitrationOperation(driver: factory.makeDriver(volume: volume), timeout: timeout)
        return try await withTaskCancellationHandler {
            try Task.checkCancellation()
            return try await operation.run()
        } onCancel: {
            operation.cancel()
        }
    }
}

final class DiskArbitrationOperation: @unchecked Sendable {
    private enum Phase { case idle, unmounting, ejecting, finished }

    private let lock = NSLock()
    private let driver: any DiskArbitrationCallbackDriving
    private let timeout: Duration
    private var phase: Phase = .idle
    private var continuation: CheckedContinuation<EjectExecution, Error>?
    private var terminalResult: Result<EjectExecution, Error>?
    private var timeoutTask: Task<Void, Never>?

    init(driver: any DiskArbitrationCallbackDriving, timeout: Duration) throws {
        self.driver = driver
        self.timeout = timeout
    }

    func run() async throws -> EjectExecution {
        try await withCheckedThrowingContinuation { continuation in
            var immediate: Result<EjectExecution, Error>?
            lock.withLock {
                if let terminalResult {
                    immediate = terminalResult
                    return
                }
                guard phase == .idle else {
                    immediate = .failure(SafeEjectError.cancelled)
                    return
                }
                self.continuation = continuation
                phase = .unmounting
                timeoutTask = Task { [weak self, timeout] in
                    try? await Task.sleep(for: timeout)
                    self?.timeOut()
                }
                driver.beginUnmount { [weak self] result in self?.unmountCompleted(result) }
            }
            if let immediate {
                continuation.resume(with: immediate)
                return
            }
        }
    }

    func cancel() { finish(.failure(SafeEjectError.cancelled)) }
    func timeOut() { finish(.failure(SafeEjectError.timedOut)) }

    private func unmountCompleted(_ result: Result<Void, SafeEjectError>) {
        switch result {
        case let .failure(error):
            finish(.failure(error), requiredPhase: .unmounting)
        case .success:
            lock.withLock {
                guard phase == .unmounting, terminalResult == nil else { return }
                phase = .ejecting
                driver.beginEject { [weak self] result in self?.ejectCompleted(result) }
            }
        }
    }

    private func ejectCompleted(_ result: Result<Void, SafeEjectError>) {
        switch result {
        case let .failure(error): finish(.failure(error), requiredPhase: .ejecting)
        case .success:
            finish(.success(EjectExecution(unmountResult: .succeeded, ejectResult: .succeeded, deviceEvidence: driver.deviceEvidence)), requiredPhase: .ejecting)
        }
    }

    private func finish(_ result: Result<EjectExecution, Error>, requiredPhase: Phase? = nil) {
        var continuationToResume: CheckedContinuation<EjectExecution, Error>?
        var didFinish = false
        lock.withLock {
            guard phase != .finished, terminalResult == nil else { return }
            if let requiredPhase, phase != requiredPhase { return }
            phase = .finished
            terminalResult = result
            continuationToResume = continuation
            continuation = nil
            didFinish = true
        }
        guard didFinish else { return }
        timeoutTask?.cancel()
        timeoutTask = nil
        driver.invalidate()
        continuationToResume?.resume(with: result)
    }
}

struct SystemDiskArbitrationDriverFactory: DiskArbitrationDriverMaking {
    func makeDriver(volume: MountedVolume) throws -> any DiskArbitrationCallbackDriving {
        try SystemDiskArbitrationDriver(volume: volume)
    }
}

private final class SystemDiskArbitrationDriver: @unchecked Sendable, DiskArbitrationCallbackDriving {
    private let session: DASession
    private let disk: DADisk

    init(volume: MountedVolume) throws {
        guard let session = DASessionCreate(kCFAllocatorDefault),
              let volumeDisk = DADiskCreateFromVolumePath(kCFAllocatorDefault, session, volume.mountURL as CFURL) else {
            throw SafeEjectError.volumeMismatch("Disk Arbitration could not resolve the expected mount path.")
        }
        self.session = session
        disk = DADiskCopyWholeDisk(volumeDisk) ?? volumeDisk
        DASessionSetDispatchQueue(session, DispatchQueue.global(qos: .utility))
    }

    var deviceEvidence: String? { DADiskGetBSDName(disk).map(String.init(cString:)) }

    func beginUnmount(_ completion: @escaping @Sendable (Result<Void, SafeEjectError>) -> Void) {
        let context = Unmanaged.passRetained(DiskCallbackBox(completion)).toOpaque()
        DADiskUnmount(disk, DADiskUnmountOptions(kDADiskUnmountOptionWhole), { _, dissenter, context in
            let box = Unmanaged<DiskCallbackBox>.fromOpaque(context!).takeRetainedValue()
            if let dissenter { box.completion(.failure(.unmountFailed(diskArbitrationMessage(dissenter)))) }
            else { box.completion(.success(())) }
        }, context)
    }

    func beginEject(_ completion: @escaping @Sendable (Result<Void, SafeEjectError>) -> Void) {
        let context = Unmanaged.passRetained(DiskCallbackBox(completion)).toOpaque()
        DADiskEject(disk, DADiskEjectOptions(kDADiskEjectOptionDefault), { _, dissenter, context in
            let box = Unmanaged<DiskCallbackBox>.fromOpaque(context!).takeRetainedValue()
            if let dissenter { box.completion(.failure(.ejectFailed(diskArbitrationMessage(dissenter)))) }
            else { box.completion(.success(())) }
        }, context)
    }

    func invalidate() { DASessionSetDispatchQueue(session, nil) }

}

private final class DiskCallbackBox: @unchecked Sendable {
    let completion: @Sendable (Result<Void, SafeEjectError>) -> Void
    init(_ completion: @escaping @Sendable (Result<Void, SafeEjectError>) -> Void) { self.completion = completion }
}

private func diskArbitrationMessage(_ dissenter: DADissenter) -> String {
    (DADissenterGetStatusString(dissenter) as String?) ?? "Disk Arbitration status \(DADissenterGetStatus(dissenter))"
}
