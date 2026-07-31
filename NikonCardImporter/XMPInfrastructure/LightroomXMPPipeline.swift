import CryptoKit
import Foundation

enum XMPFailurePoint: Equatable, Sendable { case extraction, write, parse, readBack, validation }
protocol XMPFailureInjecting: Sendable { func shouldFail(at point: XMPFailurePoint) -> Bool }
struct NoXMPFailures: XMPFailureInjecting { func shouldFail(at point: XMPFailurePoint) -> Bool { false } }

struct MetadataPipelineError: LocalizedError, Sendable {
    let stage: MetadataFailureStage
    let message: String
    var errorDescription: String? { "\(stage.rawValue.capitalized): \(message)" }
}

struct SidecarResolution: Hashable, Sendable {
    let targetURL: URL
    let baseline: SidecarBaseline?
    let hifOwnedSidecars: [URL]
}

struct NEFSidecarResolver: Sendable {
    func resolve(nefURL: URL) throws -> SidecarResolution {
        let base = nefURL.deletingPathExtension()
        let plain = base.appendingPathExtension("xmp")
        let qualified = URL(fileURLWithPath: base.path + ".nef_xmp")
        let plainOwner = try owner(of: plain)
        let qualifiedOwner = try owner(of: qualified)
        let nefOwned = [(plain, plainOwner), (qualified, qualifiedOwner)].filter { $0.1 == "NEF" }
        guard nefOwned.count < 2 else { throw MetadataPipelineError(stage: .ownership, message: "Both .xmp and .nef_xmp declare NEF ownership.") }
        let hifOwned = [(plain, plainOwner), (qualified, qualifiedOwner)].compactMap { $0.1 == "HIF" ? $0.0 : nil }
        if let selected = nefOwned.first?.0 { return SidecarResolution(targetURL: selected, baseline: .existingSidecar, hifOwnedSidecars: hifOwned) }

        if FileManager.default.fileExists(atPath: qualified.path), qualifiedOwner == nil {
            return SidecarResolution(targetURL: qualified, baseline: .existingSidecar, hifOwnedSidecars: hifOwned)
        }
        if !FileManager.default.fileExists(atPath: plain.path) {
            return SidecarResolution(targetURL: plain, baseline: nil, hifOwnedSidecars: hifOwned)
        }
        let hifExists = ["HIF", "hif"].contains { FileManager.default.fileExists(atPath: base.appendingPathExtension($0).path) }
        if plainOwner == nil, !hifExists {
            return SidecarResolution(targetURL: plain, baseline: .existingSidecar, hifOwnedSidecars: hifOwned)
        }
        if !FileManager.default.fileExists(atPath: qualified.path) {
            return SidecarResolution(targetURL: qualified, baseline: nil, hifOwnedSidecars: hifOwned)
        }
        if qualifiedOwner == nil {
            return SidecarResolution(targetURL: qualified, baseline: .existingSidecar, hifOwnedSidecars: hifOwned)
        }
        throw MetadataPipelineError(stage: .ownership, message: "No writable NEF-owned sidecar is available.")
    }

    func owner(of url: URL) throws -> String? {
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        let document: XMLDocument
        do { document = try XMLDocument(data: Data(contentsOf: url), options: [.nodePreserveAll]) }
        catch { throw MetadataPipelineError(stage: .ownership, message: "Cannot parse ownership in \(url.lastPathComponent).") }
        let nodes = try document.nodes(forXPath: "//@*[local-name()='SidecarForExtension'] | //*[local-name()='SidecarForExtension']")
            .filter { $0.uri == "http://ns.adobe.com/photoshop/1.0/" }
        let owners = Set(nodes.compactMap(\.stringValue).map { $0.trimmingCharacters(in: .whitespacesAndNewlines).uppercased() }.filter { !$0.isEmpty })
        guard owners.count < 2 else { throw MetadataPipelineError(stage: .ownership, message: "Sidecar contains conflicting ownership values.") }
        return owners.first
    }
}

struct XMPWriteResult: Hashable, Sendable {
    let sidecarURL: URL
    let baseline: SidecarBaseline
    let embeddedXMPFound: Bool
    let cameraDefaultsPreserved: Bool
    let existingEditsPreserved: Bool
    let hlgDetected: Bool
    let hlgEvidence: String
    let flashMetadataWritten: Bool
}

struct XMPLangAlt {
    static let iptcNamespace = "http://iptc.org/std/Iptc4xmpCore/1.0/xmlns/"
    private static let rdfNamespace = "http://www.w3.org/1999/02/22-rdf-syntax-ns#"
    private static let xmlNamespace = "http://www.w3.org/XML/1998/namespace"

    static func set(_ document: XMLDocument, description: XMLElement, qualifiedName: String, localName: String, value: String) throws {
        for node in try document.nodes(forXPath: "//@*[local-name()='\(localName)'] | //*[local-name()='\(localName)']") where node.uri == iptcNamespace {
            node.detach()
        }
        let property = XMLElement(name: qualifiedName)
        let alternatives = XMLElement(name: "rdf:Alt")
        let item = XMLElement(name: "rdf:li")
        item.addAttribute(XMLNode.attribute(withName: "xml:lang", stringValue: "x-default") as! XMLNode)
        item.stringValue = value
        alternatives.addChild(item); property.addChild(alternatives); description.addChild(property)
    }

    static func xDefaultValue(in document: XMLDocument, localName: String) throws -> String? {
        let matching = try document.nodes(forXPath: "//@*[local-name()='\(localName)'] | //*[local-name()='\(localName)']")
            .filter { $0.uri == iptcNamespace }
        guard matching.count == 1, let property = matching[0] as? XMLElement else { return nil }
        let propertyElements = property.children?.compactMap { $0 as? XMLElement } ?? []
        guard propertyElements.count == 1, propertyElements[0].localName == "Alt", propertyElements[0].uri == rdfNamespace else { return nil }
        let items = propertyElements[0].children?.compactMap { $0 as? XMLElement } ?? []
        guard items.count == 1, items[0].localName == "li", items[0].uri == rdfNamespace else { return nil }
        let language = items[0].attributes?.filter { $0.localName == "lang" && $0.uri == xmlNamespace }
        guard language?.count == 1, language?.first?.stringValue == "x-default" else { return nil }
        return items[0].stringValue
    }
}

struct XMPKeywordBag {
    static let dcNamespace = "http://purl.org/dc/elements/1.1/"
    private static let rdfNamespace = "http://www.w3.org/1999/02/22-rdf-syntax-ns#"

    static func add(_ keyword: String, to document: XMLDocument, description: XMLElement) throws {
        var keywords = try values(in: document)
        guard !keywords.contains(where: { $0.caseInsensitiveCompare(keyword) == .orderedSame }) else { return }
        keywords.append(keyword)

        try replaceValues(keywords, in: document, description: description)
    }

    static func remove(_ keywordsToRemove: [String], from document: XMLDocument, description: XMLElement) throws {
        let removals = Set(keywordsToRemove.map { $0.lowercased() })
        let existing = try values(in: document)
        let retained = existing.filter { !removals.contains($0.lowercased()) }
        guard retained.count != existing.count else { return }

        try replaceValues(retained, in: document, description: description)
    }

    private static func replaceValues(_ keywords: [String], in document: XMLDocument, description: XMLElement) throws {
        for node in try subjectNodes(in: document) { node.detach() }
        guard !keywords.isEmpty else { return }
        let subject = XMLElement(name: "dc:subject")
        let bag = XMLElement(name: "rdf:Bag")
        for value in keywords {
            let item = XMLElement(name: "rdf:li")
            item.stringValue = value
            bag.addChild(item)
        }
        subject.addChild(bag)
        description.addChild(subject)
    }

    static func contains(_ keyword: String, in document: XMLDocument) throws -> Bool {
        try values(in: document).contains { $0.caseInsensitiveCompare(keyword) == .orderedSame }
    }

    static func values(in document: XMLDocument) throws -> [String] {
        var values: [String] = []
        for subject in try subjectNodes(in: document) {
            if subject.kind == .attribute {
                if let value = normalized(subject.stringValue) { values.append(value) }
                continue
            }
            let items = try subject.nodes(forXPath: ".//*[local-name()='li']").filter { $0.uri == rdfNamespace }
            if items.isEmpty {
                if let value = normalized(subject.stringValue) { values.append(value) }
            } else {
                values.append(contentsOf: items.compactMap { normalized($0.stringValue) })
            }
        }
        return values
    }

    private static func subjectNodes(in document: XMLDocument) throws -> [XMLNode] {
        try document.nodes(forXPath: "//@*[local-name()='subject'] | //*[local-name()='subject']")
            .filter { $0.uri == dcNamespace }
    }

    private static func normalized(_ value: String?) -> String? {
        guard let value = value?.trimmingCharacters(in: .whitespacesAndNewlines), !value.isEmpty else { return nil }
        return value
    }
}

actor LightroomXMPWriter {
    private let extractor: any EmbeddedXMPExtracting
    private let resolver: NEFSidecarResolver
    private let failures: any XMPFailureInjecting
    private let fileManager: FileManager
    private let flashFormatter = NikonFlashFormatter()

    init(extractor: any EmbeddedXMPExtracting, resolver: NEFSidecarResolver = NEFSidecarResolver(),
         failures: any XMPFailureInjecting = NoXMPFailures(), fileManager: FileManager = .default) {
        self.extractor = extractor; self.resolver = resolver; self.failures = failures; self.fileManager = fileManager
    }

    func process(nefURL: URL, metadata: NikonMetadata) async throws -> XMPWriteResult {
        let resolution = try resolver.resolve(nefURL: nefURL)
        let existing = resolution.baseline == .existingSidecar
        let protectedHashes = try Dictionary(uniqueKeysWithValues: resolution.hifOwnedSidecars.map { ($0, try sha256($0)) })
        let baselineData: Data
        let baseline: SidecarBaseline
        let embedded: Bool
        if existing {
            baselineData = try Data(contentsOf: resolution.targetURL); baseline = .existingSidecar; embedded = false
        } else {
            if failures.shouldFail(at: .extraction) { throw MetadataPipelineError(stage: .extraction, message: "Injected extraction failure.") }
            do {
                if let packet = try await extractor.extractEmbeddedXMP(from: nefURL), !packet.isEmpty {
                    baselineData = packet; baseline = .embeddedXMP; embedded = true
                } else {
                    baselineData = Self.minimalPacket; baseline = .minimalPacket; embedded = false
                }
            } catch { throw MetadataPipelineError(stage: .extraction, message: error.localizedDescription) }
        }

        let document: XMLDocument
        do { document = try XMLDocument(data: baselineData, options: [.nodePreserveAll]) }
        catch { throw MetadataPipelineError(stage: .parse, message: "Baseline XMP is not valid XML.") }
        let crdBefore = try semanticValues(document, namespace: Self.crd)
        let unrelatedBefore = existing ? try unrelatedValues(document) : [:]
        let hlg = metadata.colorSpace?.caseInsensitiveCompare("BT.2100") == .orderedSame
        let evidence = hlg ? "ColorSpace=BT.2100" : (metadata.pictureControlName?.localizedCaseInsensitiveContains("HLG") == true ? "PictureControlName supporting-only" : "none")
        let flash = flashFormatter.format(metadata.flash.normalized)
        let hasFlashMetadata = metadata.flash.normalized != nil
        do { try merge(document, isNew: !existing, hlg: hlg, hasFlashMetadata: hasFlashMetadata, flash: flash) }
        catch { throw MetadataPipelineError(stage: .merge, message: error.localizedDescription) }

        let crdAfter = try semanticValues(document, namespace: Self.crd)
        let unrelatedAfter = existing ? try unrelatedValues(document) : [:]
        let crdPreserved = crdBefore == crdAfter
        let editsPreserved = !existing || unrelatedBefore == unrelatedAfter
        let temp = resolution.targetURL.deletingLastPathComponent().appendingPathComponent(".\(resolution.targetURL.lastPathComponent).\(UUID().uuidString).tmp")
        defer { try? fileManager.removeItem(at: temp) }
        if failures.shouldFail(at: .write) { throw MetadataPipelineError(stage: .write, message: "Injected write failure.") }
        do { try document.xmlData(options: [.nodePreserveAll]).write(to: temp, options: .atomic) }
        catch { throw MetadataPipelineError(stage: .write, message: error.localizedDescription) }
        if failures.shouldFail(at: .readBack) { throw MetadataPipelineError(stage: .readBack, message: "Injected read-back failure.") }
        let readBack = try Data(contentsOf: temp)
        if failures.shouldFail(at: .parse) { throw MetadataPipelineError(stage: .parse, message: "Injected parse failure.") }
        let validated: XMLDocument
        do { validated = try XMLDocument(data: readBack, options: [.nodePreserveAll]) }
        catch { throw MetadataPipelineError(stage: .parse, message: "Completed XMP is not parseable.") }
        if failures.shouldFail(at: .validation) { throw MetadataPipelineError(stage: .validation, message: "Injected validation failure.") }
        guard try value(validated, localName: "SidecarForExtension", namespace: Self.photoshop) == "NEF",
              crdPreserved, editsPreserved else {
            throw MetadataPipelineError(stage: .validation, message: "Managed values or preservation checks failed.")
        }
        if let flash {
            guard try XMPLangAlt.xDefaultValue(in: validated, localName: "AltTextAccessibility") == flash.altText,
                  try XMPLangAlt.xDefaultValue(in: validated, localName: "ExtDescrAccessibility") == flash.extendedDescription else {
                throw MetadataPipelineError(stage: .validation, message: "Compact flash fields are missing or in the wrong namespace.")
            }
        }
        if !existing {
            guard try value(validated, localName: "HasSettings", namespace: Self.crs) == (hlg ? "True" : "False"),
                  try value(validated, localName: "HasCrop", namespace: Self.crs) == "False",
                  try value(validated, localName: "AlreadyApplied", namespace: Self.crs) == "False" else {
                throw MetadataPipelineError(stage: .validation, message: "New-sidecar initialization is incomplete.")
            }
        }
        if hlg {
            guard try XMPKeywordBag.contains("HLG", in: validated),
                  try value(validated, localName: "IsMergedHDR", namespace: Self.aux) == "True",
                  try value(validated, localName: "HDREditMode", namespace: Self.crs) == "1" else {
                throw MetadataPipelineError(stage: .validation, message: "BT.2100 NEF sidecar is missing its HLG keyword or Lightroom HDR activation.")
            }
            if !existing {
                guard try value(validated, localName: "Version", namespace: Self.crs) == "18.4",
                      try value(validated, localName: "CompatibleVersion", namespace: Self.crs) == "285212672",
                      try value(validated, localName: "ProcessVersion", namespace: Self.crs) == "15.4" else {
                    throw MetadataPipelineError(stage: .validation, message: "New HLG initialization is incomplete.")
                }
            }
        }
        if hasFlashMetadata {
            guard try XMPKeywordBag.contains("flash", in: validated),
                  !(try XMPKeywordBag.contains("flash_ok", in: validated)),
                  !(try XMPKeywordBag.contains("flash_misfire", in: validated)) else {
                throw MetadataPipelineError(stage: .validation, message: "NEF sidecar has invalid managed flash keywords.")
            }
        }
        for (url, before) in protectedHashes where try sha256(url) != before {
            throw MetadataPipelineError(stage: .validation, message: "An HIF-owned sidecar changed.")
        }
        do {
            if fileManager.fileExists(atPath: resolution.targetURL.path) {
                _ = try fileManager.replaceItemAt(resolution.targetURL, withItemAt: temp)
            } else { try fileManager.moveItem(at: temp, to: resolution.targetURL) }
        } catch { throw MetadataPipelineError(stage: .write, message: "Atomic sidecar replacement failed: \(error.localizedDescription)") }
        return XMPWriteResult(sidecarURL: resolution.targetURL, baseline: baseline, embeddedXMPFound: embedded,
                              cameraDefaultsPreserved: crdPreserved, existingEditsPreserved: editsPreserved,
                              hlgDetected: hlg, hlgEvidence: evidence, flashMetadataWritten: flash != nil)
    }

    private func merge(
        _ document: XMLDocument,
        isNew: Bool,
        hlg: Bool,
        hasFlashMetadata: Bool,
        flash: NikonFlashFormatter.Output?
    ) throws {
        let description = try ensureDescription(document)
        for (prefix, uri) in Self.namespaces { if description.namespaces?.contains(where: { $0.name == prefix }) != true { description.addNamespace(XMLNode.namespace(withName: prefix, stringValue: uri) as! XMLNode) } }
        var fields = [("photoshop:SidecarForExtension", "NEF")]
        if isNew {
            fields += [("crs:HasSettings", hlg ? "True" : "False"), ("crs:HasCrop", "False"), ("crs:AlreadyApplied", "False")]
            if hlg {
                fields += [
                    ("aux:IsMergedHDR", "True"),
                    ("crs:HDREditMode", "1"),
                    ("crs:Version", "18.4"),
                    ("crs:CompatibleVersion", "285212672"),
                    ("crs:ProcessVersion", "15.4")
                ]
            }
        } else if hlg {
            fields += [("aux:IsMergedHDR", "True"), ("crs:HDREditMode", "1")]
        }
        for (name, value) in fields { try set(document, description: description, qualifiedName: name, value: value) }
        if hlg { try XMPKeywordBag.add("HLG", to: document, description: description) }
        if hasFlashMetadata {
            try XMPKeywordBag.remove(["flash_ok", "flash_misfire"], from: document, description: description)
            try XMPKeywordBag.add("flash", to: document, description: description)
        }
        if let flash {
            try XMPLangAlt.set(document, description: description, qualifiedName: "Iptc4xmpCore:AltTextAccessibility", localName: "AltTextAccessibility", value: flash.altText)
            try XMPLangAlt.set(document, description: description, qualifiedName: "Iptc4xmpCore:ExtDescrAccessibility", localName: "ExtDescrAccessibility", value: flash.extendedDescription)
        }
    }

    private func ensureDescription(_ document: XMLDocument) throws -> XMLElement {
        if let existing = try document.nodes(forXPath: "//*[local-name()='Description']").first as? XMLElement { return existing }
        guard let rdf = try document.nodes(forXPath: "//*[local-name()='RDF']").first as? XMLElement else { throw MetadataPipelineError(stage: .merge, message: "XMP has no RDF container.") }
        let description = XMLElement(name: "rdf:Description"); rdf.addChild(description); return description
    }

    private func set(_ document: XMLDocument, description: XMLElement, qualifiedName: String, value: String) throws {
        let components = qualifiedName.split(separator: ":", maxSplits: 1).map(String.init)
        let local = components.last ?? qualifiedName
        guard let prefix = components.first, components.count == 2, let namespace = Self.namespaces[prefix] else {
            throw MetadataPipelineError(stage: .merge, message: "Unknown managed XMP namespace for \(qualifiedName).")
        }
        try remove(document, localName: local, namespace: namespace)
        description.addAttribute(XMLNode.attribute(withName: qualifiedName, stringValue: value) as! XMLNode)
    }

    private func remove(_ document: XMLDocument, localName: String, namespace: String) throws {
        for node in try document.nodes(forXPath: "//@*[local-name()='\(localName)'] | //*[local-name()='\(localName)']") where node.uri == namespace {
            node.detach()
        }
    }

    private func value(_ document: XMLDocument, localName: String, namespace: String) throws -> String? {
        try document.nodes(forXPath: "//@*[local-name()='\(localName)'] | //*[local-name()='\(localName)']")
            .first(where: { $0.uri == namespace })?.stringValue
    }

    private func semanticValues(_ document: XMLDocument, namespace: String? = nil) throws -> [String: [String]] {
        let nodes = try document.nodes(forXPath: "//@* | //*[not(*)]")
        var values: [String: [String]] = [:]
        for node in nodes {
            if let namespace, node.uri != namespace { continue }
            let key = "\(node.uri ?? "")|\(node.localName ?? node.name ?? "")"
            values[key, default: []].append(node.stringValue ?? "")
        }
        return values.mapValues { $0.sorted() }
    }

    private func unrelatedValues(_ document: XMLDocument) throws -> [String: [String]] {
        let managed = Set([
            "\(Self.photoshop)|SidecarForExtension", "\(Self.dc)|subject",
            "\(Self.iptc)|AltTextAccessibility", "\(Self.iptc)|ExtDescrAccessibility",
            "\(Self.aux)|IsMergedHDR", "\(Self.crs)|HDREditMode",
        ])
        let nodes = try document.nodes(forXPath: "//@* | //*[not(*)]")
        var values: [String: [String]] = [:]
        for node in nodes {
            // rdf:Description is a structural container, not user metadata.
            // Moving its final managed property can make it newly empty without
            // changing any unrelated semantic value.
            if node.kind == .element,
               node.uri == Self.rdf,
               node.localName == "Description" {
                continue
            }

            var cursor: XMLNode? = node
            var isManaged = false
            while let current = cursor {
                let key = "\(current.uri ?? "")|\(current.localName ?? current.name ?? "")"
                if managed.contains(key) { isManaged = true; break }
                cursor = current.parent
            }
            guard !isManaged else { continue }
            let key = "\(node.uri ?? "")|\(node.localName ?? node.name ?? "")"
            values[key, default: []].append(node.stringValue ?? "")
        }
        return values.mapValues { $0.sorted() }
    }

    private func sha256(_ url: URL) throws -> String { SHA256.hash(data: try Data(contentsOf: url)).map { String(format: "%02x", $0) }.joined() }

    private static let crd = "http://ns.adobe.com/camera-raw-defaults/1.0/"
    private static let photoshop = "http://ns.adobe.com/photoshop/1.0/"
    private static let crs = "http://ns.adobe.com/camera-raw-settings/1.0/"
    private static let aux = "http://ns.adobe.com/exif/1.0/aux/"
    private static let dc = XMPKeywordBag.dcNamespace
    private static let iptc = XMPLangAlt.iptcNamespace
    private static let rdf = "http://www.w3.org/1999/02/22-rdf-syntax-ns#"
    private static let namespaces = ["photoshop": photoshop, "crs": crs, "aux": aux, "dc": dc, "Iptc4xmpCore": iptc]
    private static let minimalPacket = Data("""
    <?xpacket begin='﻿' id='W5M0MpCehiHzreSzNTczkc9d'?>
    <x:xmpmeta xmlns:x='adobe:ns:meta/'><rdf:RDF xmlns:rdf='http://www.w3.org/1999/02/22-rdf-syntax-ns#'/></x:xmpmeta>
    <?xpacket end='w'?>
    """.utf8)
}

enum MetadataRunResult: Sendable { case completed(CopySessionRecord), recoverable(CopySessionRecord, MetadataOutcome) }

struct ReconciledNEFValidator: Sendable {
    private let resolver = NEFSidecarResolver()
    func validate(nefURL: URL, metadata: NikonMetadata) throws -> URL {
        let resolution = try resolver.resolve(nefURL: nefURL)
        guard resolution.baseline == .existingSidecar,
              try resolver.owner(of: resolution.targetURL) == "NEF" else {
            throw MetadataPipelineError(stage: .validation, message: "NEF has no declared NEF-owned sidecar.")
        }
        let document = try XMLDocument(data: Data(contentsOf: resolution.targetURL))
        if metadata.colorSpace?.caseInsensitiveCompare("BT.2100") == .orderedSame {
            func value(_ local: String, namespace: String) throws -> String? {
                try document.nodes(forXPath: "//@*[local-name()='\(local)'] | //*[local-name()='\(local)']")
                    .first(where: { $0.uri == namespace })?.stringValue
            }
            guard try XMPKeywordBag.contains("HLG", in: document),
                  try value("IsMergedHDR", namespace: "http://ns.adobe.com/exif/1.0/aux/") == "True",
                  try value("HDREditMode", namespace: "http://ns.adobe.com/camera-raw-settings/1.0/") == "1" else {
                throw MetadataPipelineError(stage: .validation, message: "BT.2100 NEF sidecar is missing its HLG keyword or Lightroom HDR activation.")
            }
        }
        if metadata.flash.normalized != nil {
            guard try XMPKeywordBag.contains("flash", in: document),
                  !(try XMPKeywordBag.contains("flash_ok", in: document)),
                  !(try XMPKeywordBag.contains("flash_misfire", in: document)) else {
                throw MetadataPipelineError(stage: .validation, message: "NEF sidecar has invalid managed flash keywords.")
            }
        }
        return resolution.targetURL
    }
}

actor NEFMetadataPipeline {
    private let reader: any NikonMetadataReading
    private let writer: LightroomXMPWriter
    private let persistence: any (CopyStatePersisting & MetadataStatePersisting)

    init(reader: any NikonMetadataReading, writer: LightroomXMPWriter, persistence: any (CopyStatePersisting & MetadataStatePersisting)) {
        self.reader = reader; self.writer = writer; self.persistence = persistence
    }

    func process(sessionID: String, progress: @escaping @Sendable (MetadataProgress) async -> Void) async throws -> MetadataRunResult {
        guard let session = try await persistence.loadSession(id: sessionID) else { throw MetadataPipelineError(stage: .persistence, message: "Session not found.") }
        let requiredAttempts = session.requiredNEFMetadataAttempts
        guard !requiredAttempts.isEmpty else {
            throw MetadataPipelineError(stage: .persistence, message: "The session contains no source-extension NEFs requiring metadata.")
        }
        try await persistence.transitionSession(id: session.id, status: .processingMetadata)
        let versions: MetadataToolVersions
        if let provider = reader as? any MetadataToolVersionProviding {
            versions = await provider.metadataToolVersions()
        } else {
            versions = MetadataToolVersions(exifTool: nil, configuration: nil)
        }
        var alreadyCompleted = 0
        var attempts: [CopyAttemptRecord] = []
        for attempt in requiredAttempts {
            switch attempt.status {
            case .copyVerified, .metadataPending, .metadataProcessing, .metadataRecoverable:
                attempts.append(attempt)
            case .complete:
                if try await persistence.loadMetadataOutcome(attemptID: attempt.id)?.status == .complete {
                    alreadyCompleted += 1
                } else {
                    return try await makeRecoverable(
                        session: session,
                        attempt: attempt,
                        versions: versions,
                        message: "A required source-extension NEF is marked complete without a complete metadata outcome."
                    )
                }
            default:
                return try await makeRecoverable(
                    session: session,
                    attempt: attempt,
                    versions: versions,
                    message: "A required source-extension NEF is not in a processable metadata state (\(attempt.status.rawValue))."
                )
            }
        }
        let metadataByURL: [URL: NikonMetadata]
        if attempts.isEmpty {
            metadataByURL = [:]
        } else {
            do {
                metadataByURL = try await reader.readMetadata(for: attempts.map(\.destinationURL))
            } catch {
                guard let attempt = attempts.first else { throw error }
                try await persistence.beginMetadata(attemptID: attempt.id)
                let outcome = MetadataOutcome(id: UUID().uuidString, attemptID: attempt.id, status: .recoverable, sidecarURL: nil, sidecarForExtension: nil, baseline: nil, embeddedXMPFound: false, cameraDefaultsPreserved: false, existingEditsPreserved: false, hlgDetected: false, hlgEvidence: nil, flashMetadataWritten: false, validationSummary: "No sidecar commit was made", exifToolVersion: versions.exifTool, configVersion: versions.configuration, failureStage: .extraction, lastError: "Destination NEF metadata read failed: \(error.localizedDescription)")
                try await persistence.failMetadata(outcome)
                return .recoverable(try await persistence.loadSession(id: session.id) ?? session, outcome)
            }
        }
        for (index, attempt) in attempts.enumerated() {
            var attemptedMetadata: NikonMetadata?
            var attemptedResolution: SidecarResolution?
            do {
                try await persistence.beginMetadata(attemptID: attempt.id)
                let metadata = metadataByURL[attempt.destinationURL.standardizedFileURL] ?? attempt.item.file.metadata ?? NikonMetadata(fileType: "NEF", cameraModel: nil, cameraSerialNumber: nil, shutterCount: nil, captureTimestamp: nil, captureSubseconds: nil, colorSpace: nil, pictureControlName: nil, flash: NikonFlashMetadata())
                attemptedMetadata = metadata
                attemptedResolution = try? NEFSidecarResolver().resolve(nefURL: attempt.destinationURL)
                let result = try await writer.process(nefURL: attempt.destinationURL, metadata: metadata)
                let outcome = MetadataOutcome(id: UUID().uuidString, attemptID: attempt.id, status: .complete, sidecarURL: result.sidecarURL, sidecarForExtension: "NEF", baseline: result.baseline, embeddedXMPFound: result.embeddedXMPFound, cameraDefaultsPreserved: result.cameraDefaultsPreserved, existingEditsPreserved: result.existingEditsPreserved, hlgDetected: result.hlgDetected, hlgEvidence: result.hlgEvidence, flashMetadataWritten: result.flashMetadataWritten, validationSummary: "Ownership and preservation validated", exifToolVersion: versions.exifTool, configVersion: versions.configuration, failureStage: nil, lastError: nil)
                try await persistence.completeMetadata(outcome, checksum: attempt.finalSHA256 ?? "")
                await progress(MetadataProgress(currentFile: attempt.item.file.dcimRelativePath, completedFiles: alreadyCompleted + index + 1, totalFiles: requiredAttempts.count))
            } catch {
                let pipelineError = error as? MetadataPipelineError
                let isHLG = attemptedMetadata?.colorSpace?.caseInsensitiveCompare("BT.2100") == .orderedSame
                let evidence = isHLG ? "ColorSpace=BT.2100" : (attemptedMetadata?.pictureControlName?.localizedCaseInsensitiveContains("HLG") == true ? "PictureControlName supporting-only" : nil)
                let outcome = MetadataOutcome(id: UUID().uuidString, attemptID: attempt.id, status: .recoverable, sidecarURL: attemptedResolution?.targetURL, sidecarForExtension: attemptedResolution == nil ? nil : "NEF", baseline: attemptedResolution?.baseline, embeddedXMPFound: false, cameraDefaultsPreserved: false, existingEditsPreserved: false, hlgDetected: isHLG, hlgEvidence: evidence, flashMetadataWritten: false, validationSummary: "No sidecar commit was made", exifToolVersion: versions.exifTool, configVersion: versions.configuration, failureStage: pipelineError?.stage ?? .persistence, lastError: error.localizedDescription)
                try await persistence.failMetadata(outcome)
                let updated = try await persistence.loadSession(id: session.id) ?? session
                return .recoverable(updated, outcome)
            }
        }
        let refreshed = try await persistence.loadSession(id: session.id) ?? session
        guard refreshed.attempts.allSatisfy({ $0.status == .complete }) else {
            throw MetadataPipelineError(stage: .persistence, message: "The session still contains incomplete attempts.")
        }
        for attempt in refreshed.requiredNEFMetadataAttempts {
            guard try await persistence.loadMetadataOutcome(attemptID: attempt.id)?.status == .complete else {
                return try await makeRecoverable(
                    session: refreshed,
                    attempt: attempt,
                    versions: versions,
                    message: "A required source-extension NEF has no complete metadata outcome."
                )
            }
        }
        try await persistence.transitionSession(id: session.id, status: .completed)
        return .completed(try await persistence.loadSession(id: session.id) ?? session)
    }

    private func makeRecoverable(
        session: CopySessionRecord,
        attempt: CopyAttemptRecord,
        versions: MetadataToolVersions,
        message: String
    ) async throws -> MetadataRunResult {
        let outcome = MetadataOutcome(
            id: UUID().uuidString,
            attemptID: attempt.id,
            status: .recoverable,
            sidecarURL: nil,
            sidecarForExtension: "NEF",
            baseline: nil,
            embeddedXMPFound: false,
            cameraDefaultsPreserved: false,
            existingEditsPreserved: false,
            hlgDetected: false,
            hlgEvidence: nil,
            flashMetadataWritten: false,
            validationSummary: "No sidecar commit was accepted",
            exifToolVersion: versions.exifTool,
            configVersion: versions.configuration,
            failureStage: .persistence,
            lastError: message
        )
        try await persistence.failMetadata(outcome)
        return .recoverable(try await persistence.loadSession(id: session.id) ?? session, outcome)
    }

    func recoverableSessions() async throws -> [CopySessionRecord] { try await persistence.loadMetadataRecoverableSessions() }
    func outcome(attemptID: String) async throws -> MetadataOutcome? { try await persistence.loadMetadataOutcome(attemptID: attemptID) }
}
