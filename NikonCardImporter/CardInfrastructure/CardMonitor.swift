import Foundation

protocol MountedVolumeProviding: Sendable {
    func mountedVolumes() throws -> [MountedVolume]
}

struct SystemMountedVolumeProvider: MountedVolumeProviding {
    func mountedVolumes() throws -> [MountedVolume] {
        let keys: [URLResourceKey] = [
            .volumeNameKey,
            .volumeUUIDStringKey,
            .volumeIsRemovableKey,
            .isReadableKey
        ]
        let urls = FileManager.default.mountedVolumeURLs(
            includingResourceValuesForKeys: keys,
            options: [.skipHiddenVolumes]
        ) ?? []

        return try urls.compactMap { url in
            let values = try url.resourceValues(forKeys: Set(keys))
            guard values.isReadable != false else { return nil }
            let name = values.volumeName ?? url.lastPathComponent
            let id = values.volumeUUIDString ?? url.standardizedFileURL.path
            return MountedVolume(id: id, name: name, mountURL: url.standardizedFileURL)
        }
    }
}

actor CardMonitor {
    private let provider: any MountedVolumeProviding

    init(provider: any MountedVolumeProviding = SystemMountedVolumeProvider()) {
        self.provider = provider
    }

    func detectMountedNikonVolumes() throws -> [MountedVolume] {
        try provider.mountedVolumes()
            .filter { $0.name.localizedCaseInsensitiveContains("NIKON") }
            .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }
}

struct MountedVolumeObservationState: Sendable {
    private var observedIDs: Set<String>?

    mutating func newlyMountedVolumes(
        in volumes: [MountedVolume],
        notificationsEnabled: Bool
    ) -> [MountedVolume] {
        let currentIDs = Set(volumes.map(\.id))
        defer { observedIDs = currentIDs }
        guard notificationsEnabled, let observedIDs else { return [] }
        return volumes.filter { !observedIDs.contains($0.id) }
    }
}
