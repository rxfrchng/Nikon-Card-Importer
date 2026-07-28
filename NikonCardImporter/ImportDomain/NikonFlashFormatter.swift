import Foundation

struct NikonFlashFormatter: Sendable {
    struct Output: Hashable, Sendable {
        let altText: String
        let extendedDescription: String
    }

    func format(_ flash: NormalizedNikonFlash?) -> Output? {
        guard let flash else { return nil }
        let alt: String
        if flash.wireless {
            let master = line(label: "MS", unit: flash.master)
            let groups = flash.groups.map { line(label: $0.label, unit: $0.unit) }.joined(separator: "; ")
            alt = groups.isEmpty ? master : master + "\n" + groups
        } else {
            alt = line(label: flash.master.kind == .ttl ? "i-TTL" : "M", unit: flash.master, includeTTLWord: false)
        }

        var mode: String
        switch flash.curtainMode {
        case .front: mode = "FrontC"
        case .rear: mode = "RearC"
        case .redEye: mode = "RedEye"
        }
        if flash.illuminationArea == .backgroundOnly { mode += "(B)" }
        let operation: String?
        switch (flash.bounce, flash.wideAdapter) {
        case (true, true): operation = "Bounce/Diffuser"
        case (true, false): operation = "Bounce"
        case (false, true): operation = "Diffuser"
        default: operation = nil
        }
        return Output(altText: alt, extendedDescription: operation.map { mode + " & " + $0 } ?? mode)
    }

    private func line(label: String, unit: NormalizedFlashUnit, includeTTLWord: Bool = true) -> String {
        switch unit.kind {
        case .ttl:
            let prefix = includeTTLWord ? "TTL " : ""
            return "\(label): \(prefix)\(ev(unit.cameraCompensation)), \(ev(unit.unitCompensation))"
        case .manual:
            return "\(label): \(unit.manualPower ?? "Unknown")"
        }
    }

    private func ev(_ value: Double) -> String {
        abs(value) < 0.0001 ? "±0" : String(format: "%+.1f", value)
    }
}
