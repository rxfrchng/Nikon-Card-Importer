import Foundation
import Testing
@testable import NikonCardImporter

struct SidecarResolverTests {
    @Test
    func coversOwnershipDecisionTreeAndDualNEFConflict() throws {
        let root = try m3Temp(); defer { try? FileManager.default.removeItem(at: root) }
        func scenario(_ name: String) throws -> (URL, URL, URL) {
            let folder = root.appendingPathComponent(name); try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let nef = folder.appendingPathComponent("image.NEF"); try Data("nef".utf8).write(to: nef)
            return (nef, folder.appendingPathComponent("image.xmp"), folder.appendingPathComponent("image.nef_xmp"))
        }
        let resolver = NEFSidecarResolver()

        var (nef, plain, qualified) = try scenario("plain-nef")
        try m3Packet(owner: "NEF").write(to: plain)
        #expect(try resolver.resolve(nefURL: nef).targetURL == plain)

        (nef, plain, qualified) = try scenario("qualified-nef")
        try m3Packet(owner: "NEF").write(to: qualified)
        #expect(try resolver.resolve(nefURL: nef).targetURL == qualified)

        (nef, plain, qualified) = try scenario("dual-nef")
        try m3Packet(owner: "NEF").write(to: plain); try m3Packet(owner: "NEF").write(to: qualified)
        #expect(throws: MetadataPipelineError.self) { try resolver.resolve(nefURL: nef) }

        (nef, plain, qualified) = try scenario("ownerless-qualified")
        try m3Packet(owner: nil).write(to: qualified)
        #expect(try resolver.resolve(nefURL: nef).targetURL == qualified)

        (nef, plain, qualified) = try scenario("plain-absent")
        #expect(try resolver.resolve(nefURL: nef).targetURL == plain)

        (nef, plain, qualified) = try scenario("ownerless-plain")
        try m3Packet(owner: nil).write(to: plain)
        #expect(try resolver.resolve(nefURL: nef).targetURL == plain)

        (nef, plain, qualified) = try scenario("hif-pair")
        try m3Packet(owner: nil).write(to: plain); try Data("hif".utf8).write(to: nef.deletingPathExtension().appendingPathExtension("HIF"))
        #expect(try resolver.resolve(nefURL: nef).targetURL == qualified)

        (nef, plain, qualified) = try scenario("hif-owned")
        try m3Packet(owner: "HIF").write(to: plain)
        #expect(try resolver.resolve(nefURL: nef).targetURL == qualified)

        (nef, plain, qualified) = try scenario("other-owned")
        try m3Packet(owner: "JPG").write(to: plain)
        #expect(try resolver.resolve(nefURL: nef).targetURL == qualified)

        (nef, plain, qualified) = try scenario("blocked-qualified")
        try m3Packet(owner: "HIF").write(to: plain); try m3Packet(owner: "JPG").write(to: qualified)
        #expect(throws: MetadataPipelineError.self) { try resolver.resolve(nefURL: nef) }
    }
}

struct LightroomXMPWriterTests {
    @Test
    func newWirelessFlashUsesLangAltAndPreservesTwoLineValue() async throws {
        let root = try m3Temp(); defer { try? FileManager.default.removeItem(at: root) }
        let nef = root.appendingPathComponent("wireless.NEF"); try Data("nef".utf8).write(to: nef)
        let master = NormalizedFlashUnit(kind: .manual, cameraCompensation: 0, unitCompensation: 0, manualPower: "1/32")
        let group = NormalizedFlashGroup(label: "GA", unit: NormalizedFlashUnit(kind: .ttl, cameraCompensation: 0, unitCompensation: 1, manualPower: nil))
        let flash = NormalizedNikonFlash(master: master, groups: [group], wireless: true, curtainMode: .front, illuminationArea: .backgroundOnly, bounce: false, wideAdapter: false)

        let result = try await LightroomXMPWriter(extractor: M3MetadataProvider(packet: nil)).process(nefURL: nef, metadata: m3Metadata(normalizedFlash: flash))
        let document = try XMLDocument(data: Data(contentsOf: result.sidecarURL))

        #expect(try XMPLangAlt.xDefaultValue(in: document, localName: "AltTextAccessibility") == "MS: 1/32\nGA: TTL ±0, +1.0")
        #expect(try XMPLangAlt.xDefaultValue(in: document, localName: "ExtDescrAccessibility") == "FrontC(B)")
        #expect(try m3ExactElements("AltTextAccessibility", namespace: XMPLangAlt.iptcNamespace, in: document).count == 1)
        #expect(try document.nodes(forXPath: "//@*[local-name()='AltTextAccessibility']").filter { $0.uri == XMPLangAlt.iptcNamespace }.isEmpty)
    }

    @Test
    func existingLangAltIsUpdatedWithoutDuplicatesOrWrongNamespaceDamage() async throws {
        let root = try m3Temp(); defer { try? FileManager.default.removeItem(at: root) }
        let nef = root.appendingPathComponent("existing-flash.NEF"); try Data("nef".utf8).write(to: nef)
        let sidecar = root.appendingPathComponent("existing-flash.xmp")
        try m3PacketWithLangAlt(owner: "NEF", alt: "Old alt", extended: "Old extended", includeWrongNamespaceLookalike: true).write(to: sidecar)
        let flash = NormalizedNikonFlash(master: NormalizedFlashUnit(kind: .manual, cameraCompensation: 0, unitCompensation: 0, manualPower: "1/8"), groups: [], wireless: false, curtainMode: .rear, illuminationArea: .entireFrame, bounce: true, wideAdapter: false)

        _ = try await LightroomXMPWriter(extractor: M3MetadataProvider(packet: nil)).process(nefURL: nef, metadata: m3Metadata(normalizedFlash: flash))
        let document = try XMLDocument(data: Data(contentsOf: sidecar))

        #expect(try XMPLangAlt.xDefaultValue(in: document, localName: "AltTextAccessibility") == "M: 1/8")
        #expect(try XMPLangAlt.xDefaultValue(in: document, localName: "ExtDescrAccessibility") == "RearC & Bounce")
        #expect(try m3ExactElements("AltTextAccessibility", namespace: XMPLangAlt.iptcNamespace, in: document).count == 1)
        #expect(try m3ExactElements("ExtDescrAccessibility", namespace: XMPLangAlt.iptcNamespace, in: document).count == 1)
        #expect(try m3ExactElements("AltTextAccessibility", namespace: "https://example.invalid/iptc-lookalike/", in: document).first?.stringValue == "Keep me")
    }

    @Test
    func scalarAndWrongNamespaceLookalikesAreNotValidLangAlt() throws {
        let document = try XMLDocument(xmlString: """
        <x:xmpmeta xmlns:x='adobe:ns:meta/' xmlns:rdf='http://www.w3.org/1999/02/22-rdf-syntax-ns#'>
          <rdf:RDF><rdf:Description xmlns:Iptc4xmpCore='http://iptc.org/std/Iptc4xmpCore/1.0/xmlns/' xmlns:foo='https://example.invalid/iptc-lookalike/' Iptc4xmpCore:AltTextAccessibility='scalar'>
            <foo:AltTextAccessibility><rdf:Alt><rdf:li xml:lang='x-default'>wrong namespace</rdf:li></rdf:Alt></foo:AltTextAccessibility>
          </rdf:Description></rdf:RDF>
        </x:xmpmeta>
        """)

        #expect(try XMPLangAlt.xDefaultValue(in: document, localName: "AltTextAccessibility") == nil)
        #expect(try XMPLangAlt.xDefaultValue(in: document, localName: "ExtDescrAccessibility") == nil)
    }

    @Test
    func hifOwnedSidecarIsInvariantAndForcesQualifiedNEFSidecar() async throws {
        let root = try m3Temp(); defer { try? FileManager.default.removeItem(at: root) }
        let nef = root.appendingPathComponent("pair.NEF"); try Data("nef".utf8).write(to: nef)
        try Data("hif".utf8).write(to: root.appendingPathComponent("pair.HIF"))
        let hifSidecar = root.appendingPathComponent("pair.xmp")
        let before = m3Packet(owner: "HIF", extra: "photoshop:DateCreated='2026-01-01'"); try before.write(to: hifSidecar)
        let writer = LightroomXMPWriter(extractor: M3MetadataProvider(packet: m3EmbeddedPacket()))

        let result = try await writer.process(nefURL: nef, metadata: m3Metadata())

        #expect(result.sidecarURL.lastPathComponent == "pair.nef_xmp")
        #expect(try Data(contentsOf: hifSidecar) == before)
        #expect(!FileManager.default.fileExists(atPath: root.appendingPathComponent("pair.hif_xmp").path))
    }

    @Test
    func embeddedCRDBaselineIsPreservedAndNewSDRIsInitialized() async throws {
        let root = try m3Temp(); defer { try? FileManager.default.removeItem(at: root) }
        let nef = root.appendingPathComponent("sdr.NEF"); try Data("nef".utf8).write(to: nef)
        let writer = LightroomXMPWriter(extractor: M3MetadataProvider(packet: m3EmbeddedPacket()))

        let result = try await writer.process(nefURL: nef, metadata: m3Metadata())
        let text = try String(contentsOf: result.sidecarURL, encoding: .utf8)

        #expect(result.baseline == .embeddedXMP)
        #expect(result.cameraDefaultsPreserved)
        #expect(text.contains("Camera HLG Standard"))
        #expect(text.contains("crd:CameraProfile"))
        #expect(text.contains("crs:HasSettings=\"False\"") || text.contains("crs:HasSettings='False'"))
        #expect(text.contains("crs:HasCrop=\"False\"") || text.contains("crs:HasCrop='False'"))
        #expect(text.contains("photoshop:SidecarForExtension=\"NEF\"") || text.contains("photoshop:SidecarForExtension='NEF'"))
        #expect(!text.contains("xmp:Label"))
        #expect(!text.contains("LabelColor"))
        #expect(!text.contains("dc:subject"))
    }

    @Test
    func minimalFallbackCreatesValidPacket() async throws {
        let root = try m3Temp(); defer { try? FileManager.default.removeItem(at: root) }
        let nef = root.appendingPathComponent("minimal.NEF"); try Data("nef".utf8).write(to: nef)
        let writer = LightroomXMPWriter(extractor: M3MetadataProvider(packet: nil))

        let result = try await writer.process(nefURL: nef, metadata: m3Metadata())

        #expect(result.baseline == .minimalPacket)
        _ = try XMLDocument(data: Data(contentsOf: result.sidecarURL))
    }

    @Test
    func existingLabelsAndEditsSurviveWhileBT2100RestoresHDRActivationAndAddsKeyword() async throws {
        let root = try m3Temp(); defer { try? FileManager.default.removeItem(at: root) }
        let nef = root.appendingPathComponent("edited.NEF"); try Data("nef".utf8).write(to: nef)
        let sidecar = root.appendingPathComponent("edited.xmp")
        try m3Packet(owner: "NEF", extra: "xmlns:xmp='http://ns.adobe.com/xap/1.0/' xmlns:aux='http://ns.adobe.com/exif/1.0/aux/' xmp:Label='Green' photoshop:LabelColor='green' aux:IsMergedHDR='False' crs:HDREditMode='0' crs:HasCrop='True' crs:CropTop='0.125' crs:ProcessVersion='11.0' crs:Exposure2012='+0.45'").write(to: sidecar)
        let writer = LightroomXMPWriter(extractor: M3MetadataProvider(packet: nil))

        _ = try await writer.process(nefURL: nef, metadata: m3Metadata(colorSpace: "BT.2100", pictureControl: "Camera HLG Standard"))
        let document = try XMLDocument(data: Data(contentsOf: sidecar))

        #expect(try m3Value("HasCrop", in: document) == "True")
        #expect(try m3Value("CropTop", in: document) == "0.125")
        #expect(try m3Value("ProcessVersion", in: document) == "11.0")
        #expect(try m3Value("Exposure2012", in: document) == "+0.45")
        #expect(try m3Value("IsMergedHDR", in: document) == "True")
        #expect(try m3Value("HDREditMode", in: document) == "1")
        #expect(try m3Value("Label", in: document) == "Green")
        #expect(try m3Value("LabelColor", in: document) == "green")
        #expect(try XMPKeywordBag.values(in: document) == ["HLG"])
    }

    @Test
    func existingExifToolMultiDescriptionPacketPreservesSemanticMetadataAndLabels() async throws {
        let root = try m3Temp(); defer { try? FileManager.default.removeItem(at: root) }
        let nef = root.appendingPathComponent("multi.NEF")
        try Data("nef".utf8).write(to: nef)
        let sidecar = root.appendingPathComponent("multi.xmp")
        try Data("""
        <?xpacket begin='﻿' id='W5M0MpCehiHzreSzNTczkc9d'?>
        <x:xmpmeta xmlns:x='adobe:ns:meta/'>
          <rdf:RDF xmlns:rdf='http://www.w3.org/1999/02/22-rdf-syntax-ns#'>
            <rdf:Description rdf:about='' xmlns:crd='http://ns.adobe.com/camera-raw-defaults/1.0/'>
              <crd:Exposure2012>0.33</crd:Exposure2012>
              <crd:Highlights2012>-21</crd:Highlights2012>
              <crd:CameraProfile>Camera Neutral</crd:CameraProfile>
            </rdf:Description>
            <rdf:Description rdf:about='' xmlns:crs='http://ns.adobe.com/camera-raw-settings/1.0/'>
              <crs:HasCrop>True</crs:HasCrop>
              <crs:CropTop>0.125</crs:CropTop>
              <crs:ProcessVersion>11.0</crs:ProcessVersion>
            </rdf:Description>
            <rdf:Description rdf:about='' xmlns:photoshop='http://ns.adobe.com/photoshop/1.0/'>
              <photoshop:LabelColor>red</photoshop:LabelColor>
              <photoshop:SidecarForExtension>NEF</photoshop:SidecarForExtension>
            </rdf:Description>
            <rdf:Description rdf:about='' xmlns:xmp='http://ns.adobe.com/xap/1.0/'>
              <xmp:CreateDate>2026:07:23 15:40:50.61</xmp:CreateDate>
              <xmp:CreatorTool>NIKON Z 8 Ver.03.10</xmp:CreatorTool>
              <xmp:Label>Red</xmp:Label>
              <xmp:Rating>4</xmp:Rating>
            </rdf:Description>
          </rdf:RDF>
        </x:xmpmeta>
        <?xpacket end='w'?>
        """.utf8).write(to: sidecar)

        let result = try await LightroomXMPWriter(
            extractor: M3MetadataProvider(packet: nil)
        ).process(nefURL: nef, metadata: m3Metadata())
        let document = try XMLDocument(data: Data(contentsOf: sidecar))
        func exactNodes(_ localName: String, namespace: String) throws -> [XMLNode] {
            try document.nodes(
                forXPath: "//@*[local-name()='\(localName)'] | //*[local-name()='\(localName)']"
            ).filter { $0.uri == namespace }
        }

        #expect(result.baseline == .existingSidecar)
        #expect(result.cameraDefaultsPreserved)
        #expect(result.existingEditsPreserved)
        #expect(try exactNodes("Exposure2012", namespace: "http://ns.adobe.com/camera-raw-defaults/1.0/").first?.stringValue == "0.33")
        #expect(try exactNodes("Highlights2012", namespace: "http://ns.adobe.com/camera-raw-defaults/1.0/").first?.stringValue == "-21")
        #expect(try exactNodes("CameraProfile", namespace: "http://ns.adobe.com/camera-raw-defaults/1.0/").first?.stringValue == "Camera Neutral")
        #expect(try exactNodes("HasCrop", namespace: "http://ns.adobe.com/camera-raw-settings/1.0/").first?.stringValue == "True")
        #expect(try exactNodes("CropTop", namespace: "http://ns.adobe.com/camera-raw-settings/1.0/").first?.stringValue == "0.125")
        #expect(try exactNodes("ProcessVersion", namespace: "http://ns.adobe.com/camera-raw-settings/1.0/").first?.stringValue == "11.0")
        #expect(try exactNodes("CreateDate", namespace: "http://ns.adobe.com/xap/1.0/").first?.stringValue == "2026:07:23 15:40:50.61")
        #expect(try exactNodes("CreatorTool", namespace: "http://ns.adobe.com/xap/1.0/").first?.stringValue == "NIKON Z 8 Ver.03.10")
        #expect(try exactNodes("Rating", namespace: "http://ns.adobe.com/xap/1.0/").first?.stringValue == "4")
        let labels = try exactNodes("Label", namespace: "http://ns.adobe.com/xap/1.0/")
        let labelColors = try exactNodes("LabelColor", namespace: "http://ns.adobe.com/photoshop/1.0/")
        let owners = try exactNodes("SidecarForExtension", namespace: "http://ns.adobe.com/photoshop/1.0/")
        #expect(labels.count == 1)
        #expect(labels.first?.stringValue == "Red")
        #expect(labelColors.count == 1)
        #expect(labelColors.first?.stringValue == "red")
        #expect(owners.count == 1)
        #expect(owners.first?.stringValue == "NEF")
    }

    @Test
    func bt2100AddsHLGKeywordAndHDRActivationButSupportingEvidenceAloneDoesNot() async throws {
        for model in ["NIKON Z 8", "NIKON Z50_2"] {
            let root = try m3Temp(); defer { try? FileManager.default.removeItem(at: root) }
            let nef = root.appendingPathComponent("hlg.NEF"); try Data("nef".utf8).write(to: nef)
            let writer = LightroomXMPWriter(extractor: M3MetadataProvider(packet: m3EmbeddedPacket()))
            let result = try await writer.process(nefURL: nef, metadata: m3Metadata(model: model, colorSpace: "BT.2100", pictureControl: "Camera HLG Standard"))
            let document = try XMLDocument(data: Data(contentsOf: result.sidecarURL))
            #expect(result.hlgDetected)
            #expect(try XMPKeywordBag.values(in: document) == ["HLG"])
            for (name, value) in [
                ("IsMergedHDR", "True"),
                ("HDREditMode", "1"),
                ("Version", "18.4"),
                ("CompatibleVersion", "285212672"),
                ("ProcessVersion", "15.4"),
                ("HasSettings", "True")
            ] {
                #expect(try m3Value(name, in: document) == value)
            }
        }

        let root = try m3Temp(); defer { try? FileManager.default.removeItem(at: root) }
        let nef = root.appendingPathComponent("not-hlg.NEF"); try Data("nef".utf8).write(to: nef)
        let result = try await LightroomXMPWriter(extractor: M3MetadataProvider(packet: nil)).process(nefURL: nef, metadata: m3Metadata(colorSpace: "sRGB", pictureControl: "Camera HLG Standard", flashValues: ["HDR": "On (Normal)"]))
        let document = try XMLDocument(data: Data(contentsOf: result.sidecarURL))
        #expect(!result.hlgDetected)
        #expect(try XMPKeywordBag.values(in: document).isEmpty)
        #expect(try m3Value("IsMergedHDR", in: document) == nil)
        #expect(try m3Value("HDREditMode", in: document) == nil)
    }

    @Test
    func bt2100PreservesExistingKeywordsAndAddsHLGOnlyOnce() async throws {
        let root = try m3Temp(); defer { try? FileManager.default.removeItem(at: root) }
        let nef = root.appendingPathComponent("keywords.NEF"); try Data("nef".utf8).write(to: nef)
        let sidecar = root.appendingPathComponent("keywords.xmp")
        try Data("""
        <x:xmpmeta xmlns:x='adobe:ns:meta/' xmlns:rdf='http://www.w3.org/1999/02/22-rdf-syntax-ns#'>
          <rdf:RDF><rdf:Description xmlns:photoshop='http://ns.adobe.com/photoshop/1.0/' xmlns:dc='http://purl.org/dc/elements/1.1/' photoshop:SidecarForExtension='NEF'>
            <dc:subject><rdf:Bag><rdf:li>Travel</rdf:li><rdf:li>Portrait</rdf:li></rdf:Bag></dc:subject>
          </rdf:Description></rdf:RDF>
        </x:xmpmeta>
        """.utf8).write(to: sidecar)
        let writer = LightroomXMPWriter(extractor: M3MetadataProvider(packet: nil))

        _ = try await writer.process(nefURL: nef, metadata: m3Metadata(colorSpace: "BT.2100"))
        _ = try await writer.process(nefURL: nef, metadata: m3Metadata(colorSpace: "BT.2100"))
        let document = try XMLDocument(data: Data(contentsOf: sidecar))

        #expect(try XMPKeywordBag.values(in: document) == ["Travel", "Portrait", "HLG"])
        #expect(try m3Value("IsMergedHDR", in: document) == "True")
        #expect(try m3Value("HDREditMode", in: document) == "1")
    }

    @Test
    func normalizedNikonFlashAddsOneFlashKeywordAndRemovesLegacyReturnKeywords() async throws {
        let root = try m3Temp(); defer { try? FileManager.default.removeItem(at: root) }
        let normalized = NormalizedNikonFlash(
            master: NormalizedFlashUnit(kind: .ttl, cameraCompensation: 0, unitCompensation: 0, manualPower: nil),
            groups: [], wireless: false, curtainMode: .front, illuminationArea: .entireFrame,
            bounce: false, wideAdapter: false
        )

        let detectedNEF = root.appendingPathComponent("detected.NEF")
        try Data("nef".utf8).write(to: detectedNEF)
        let detectedSidecar = root.appendingPathComponent("detected.xmp")
        try Data("""
        <x:xmpmeta xmlns:x='adobe:ns:meta/' xmlns:rdf='http://www.w3.org/1999/02/22-rdf-syntax-ns#'>
          <rdf:RDF><rdf:Description xmlns:photoshop='http://ns.adobe.com/photoshop/1.0/' xmlns:dc='http://purl.org/dc/elements/1.1/' photoshop:SidecarForExtension='NEF'>
            <dc:subject><rdf:Bag><rdf:li>Travel</rdf:li><rdf:li>flash_ok</rdf:li><rdf:li>flash_misfire</rdf:li></rdf:Bag></dc:subject>
          </rdf:Description></rdf:RDF>
        </x:xmpmeta>
        """.utf8).write(to: detectedSidecar)
        _ = try await LightroomXMPWriter(extractor: M3MetadataProvider(packet: nil)).process(
            nefURL: detectedNEF,
            metadata: m3Metadata(colorSpace: "BT.2100", flashValues: ["Flash": "15"], normalizedFlash: normalized)
        )
        let detectedDocument = try XMLDocument(data: Data(contentsOf: detectedSidecar))
        #expect(try XMPKeywordBag.values(in: detectedDocument) == ["Travel", "HLG", "flash"])

        let missedNEF = root.appendingPathComponent("missed.NEF")
        try Data("nef".utf8).write(to: missedNEF)
        let missedResult = try await LightroomXMPWriter(extractor: M3MetadataProvider(packet: nil)).process(
            nefURL: missedNEF,
            metadata: m3Metadata(flashValues: ["Flash": "13"], normalizedFlash: normalized)
        )
        let missedDocument = try XMLDocument(data: Data(contentsOf: missedResult.sidecarURL))
        #expect(try XMPKeywordBag.values(in: missedDocument) == ["flash"])

        let unsupportedNEF = root.appendingPathComponent("unsupported.NEF")
        try Data("nef".utf8).write(to: unsupportedNEF)
        let unsupportedResult = try await LightroomXMPWriter(extractor: M3MetadataProvider(packet: nil)).process(
            nefURL: unsupportedNEF,
            metadata: m3Metadata(flashValues: ["Flash": "15"])
        )
        let unsupportedDocument = try XMLDocument(data: Data(contentsOf: unsupportedResult.sidecarURL))
        #expect(try XMPKeywordBag.values(in: unsupportedDocument).isEmpty)
    }

    @Test(arguments: [XMPFailurePoint.extraction, .write, .parse, .readBack, .validation])
    func injectedFailuresLeaveExistingSidecarsUnchanged(point: XMPFailurePoint) async throws {
        let root = try m3Temp(); defer { try? FileManager.default.removeItem(at: root) }
        let nef = root.appendingPathComponent("failure.NEF"); try Data("nef".utf8).write(to: nef)
        let hifSidecar = root.appendingPathComponent("failure.xmp")
        let protectedHIF = m3Packet(owner: "HIF", extra: "photoshop:DateCreated='2026-07-27'")
        try protectedHIF.write(to: hifSidecar)
        try Data("hif".utf8).write(to: root.appendingPathComponent("failure.HIF"))
        let sidecar = root.appendingPathComponent("failure.nef_xmp")
        let existing = point == .extraction ? nil : m3Packet(owner: "NEF", extra: "crs:Exposure2012='+1.00'")
        if let existing { try existing.write(to: sidecar) }
        let writer = LightroomXMPWriter(extractor: M3MetadataProvider(packet: m3EmbeddedPacket()), failures: M3Failure(point: point))

        await #expect(throws: MetadataPipelineError.self) { try await writer.process(nefURL: nef, metadata: m3Metadata()) }

        if let existing { #expect(try Data(contentsOf: sidecar) == existing) }
        else { #expect(!FileManager.default.fileExists(atPath: sidecar.path)) }
        #expect(try Data(contentsOf: hifSidecar) == protectedHIF)
    }
}

struct NikonFlashFormatterTests {
    @Test
    func exifToolCommandPreservesDescriptiveValuesAndUsesPerTagRawNumerics() {
        let file = URL(fileURLWithPath: "/fixture/Z8D_4938.NEF")
        let arguments = ExifToolNikonMetadataReader.metadataArguments(configurationURL: nil, files: [file])

        #expect(!arguments.contains("-n"))
        #expect(arguments.contains("-ColorSpace"))
        #expect(!arguments.contains("-ColorSpace#"))
        #expect(arguments.contains("-FlashExposureCompArea"))
        #expect(!arguments.contains("-FlashExposureCompArea#"))
        #expect(!arguments.contains("-Flash#"))
        for rawTag in ["-ShutterCount#", "-FlashSource#", "-ExternalFlashFlags#", "-FlashCommanderMode#", "-FlashControlMode#", "-FlashCompensation#", "-FlashExposureComp#", "-FlashCameraCompensation0301#", "-FlashPowerCode0301#", "-FlashGroupACompensation0301#", "-FlashGroupBCompensation0301#", "-FlashGroupCCompensation0301#"] {
            #expect(arguments.contains(rawTag))
        }
    }

    @Test
    func printedColorSpaceAndPrintedOrRawBackgroundAreaDecodeCorrectly() throws {
        let records: [[String: Any]] = ["Background Only", 1].enumerated().map { index, area in
            ["SourceFile": "/fixture/flash-\(index).NEF", "FileType": "NEF", "Model": "NIKON Z 8",
             "ColorSpace": "BT.2100", "FlashSource": 1, "ExternalFlashFirmware": "1.00",
             "FlashCommanderMode": 0, "FlashControlMode": 1, "FlashCompensation": 0,
             "FlashExposureComp": 0, "FlashExposureCompArea": area, "FlashSetting": "Front Curtain",
             "ExternalFlashFlags": 0]
        }
        let decoded = try ExifToolJSONDecoder().decode(JSONSerialization.data(withJSONObject: records))

        for index in records.indices {
            let metadata = try #require(decoded[URL(fileURLWithPath: "/fixture/flash-\(index).NEF")])
            #expect(metadata.colorSpace == "BT.2100")
            #expect(metadata.colorSpace != "4")
            let flash = try #require(metadata.flash.normalized)
            #expect(flash.illuminationArea == .backgroundOnly)
            #expect(NikonFlashFormatter().format(flash)?.extendedDescription == "FrontC(B)")
        }
    }

    @Test
    func formatsNonWirelessAndWirelessCompactExamples() {
        let formatter = NikonFlashFormatter()
        let ttl = NormalizedFlashUnit(kind: .ttl, cameraCompensation: 0, unitCompensation: 1, manualPower: nil)
        let nonWireless = NormalizedNikonFlash(master: ttl, groups: [], wireless: false, curtainMode: .front, illuminationArea: .backgroundOnly, bounce: true, wideAdapter: true)
        #expect(formatter.format(nonWireless) == .init(altText: "i-TTL: ±0, +1.0", extendedDescription: "FrontC(B) & Bounce/Diffuser"))

        let master = NormalizedFlashUnit(kind: .manual, cameraCompensation: 0, unitCompensation: 0, manualPower: "1/32")
        let a = NormalizedFlashGroup(label: "GA", unit: NormalizedFlashUnit(kind: .ttl, cameraCompensation: 0, unitCompensation: 1, manualPower: nil))
        let b = NormalizedFlashGroup(label: "GB", unit: NormalizedFlashUnit(kind: .manual, cameraCompensation: 0, unitCompensation: 0, manualPower: "1/64"))
        let wireless = NormalizedNikonFlash(master: master, groups: [a, b], wireless: true, curtainMode: .rear, illuminationArea: .entireFrame, bounce: false, wideAdapter: true)
        #expect(formatter.format(wireless)?.altText == "MS: 1/32\nGA: TTL ±0, +1.0; GB: 1/64")
        #expect(formatter.format(wireless)?.altText.split(separator: "\n").count == 2)
        #expect(formatter.format(wireless)?.extendedDescription == "RearC & Diffuser")
    }

    @Test
    func decoderUsesCorrected0301ManualPowerAndGroupCompensation() throws {
        let json: [[String: Any]] = [["SourceFile": "/tmp/z8.NEF", "FileType": "NEF", "Model": "NIKON Z 8", "FlashSource": 1, "ExternalFlashFirmware": "1.00", "FlashCommanderMode": 1, "FlashControlMode": 6, "FlashPowerCode0301": 30, "FlashGroupAControlMode": 1, "FlashGroupACompensation0301": 1.0, "FlashExposureComp": 0, "FlashSetting": "Front Curtain", "ExternalFlashFlags": 0]]
        let decoded = try ExifToolJSONDecoder().decode(JSONSerialization.data(withJSONObject: json))
        let flash = try #require(decoded.values.first?.flash.normalized)
        #expect(flash.master.manualPower == "1/32")
        #expect(flash.groups.first?.unit.unitCompensation == 1.0)
        #expect(NikonFlashFormatter().format(flash)?.altText == "MS: 1/32\nGA: TTL ±0, +1.0")
    }

    @Test
    func decoderUsesCorrected0301CameraAndSpeedlightCompensation() throws {
        let records: [[String: Any]] = [
            ["SourceFile": "/tmp/z6iii-zero.NEF", "FileType": "NEF", "Model": "NIKON Z6_3",
             "FlashSource": 1, "ExternalFlashFirmware": "5.01", "FlashCommanderMode": 0,
             "FlashControlMode": 2, "FlashCameraCompensation0301": 0, "FlashExposureComp": -3,
             "FlashCompensation": 0, "FlashSetting": "Front Curtain", "ExternalFlashFlags": 0],
            ["SourceFile": "/tmp/z6iii-minus-one.NEF", "FileType": "NEF", "Model": "NIKON Z6_3",
             "FlashSource": 1, "ExternalFlashFirmware": "5.01", "FlashCommanderMode": 0,
             "FlashControlMode": 2, "FlashCameraCompensation0301": -1, "FlashCompensation": 0,
             "FlashSetting": "Front Curtain", "ExternalFlashFlags": 0],
            ["SourceFile": "/tmp/z8-minus-two.NEF", "FileType": "NEF", "Model": "NIKON Z 8",
             "FlashSource": 1, "ExternalFlashFirmware": "5.01", "FlashCommanderMode": 0,
             "FlashControlMode": 2, "FlashCameraCompensation0301": -2, "FlashCompensation": 0,
             "FlashSetting": "Front Curtain", "ExternalFlashFlags": 0],
            ["SourceFile": "/tmp/z50ii-speedlight-minus-two.NEF", "FileType": "NEF", "Model": "NIKON Z50_2",
             "FlashSource": 1, "ExternalFlashFirmware": "5.01", "FlashCommanderMode": 0,
             "FlashControlMode": 2, "FlashCameraCompensation0301": 0, "FlashCompensation": -2,
             "FlashSetting": "Front Curtain", "ExternalFlashFlags": 0],
        ]
        let decoded = try ExifToolJSONDecoder().decode(JSONSerialization.data(withJSONObject: records))
        let formatter = NikonFlashFormatter()

        #expect(formatter.format(decoded[URL(fileURLWithPath: "/tmp/z6iii-zero.NEF")]?.flash.normalized)?.altText == "i-TTL: ±0, ±0")
        #expect(formatter.format(decoded[URL(fileURLWithPath: "/tmp/z6iii-minus-one.NEF")]?.flash.normalized)?.altText == "i-TTL: -1.0, ±0")
        #expect(formatter.format(decoded[URL(fileURLWithPath: "/tmp/z8-minus-two.NEF")]?.flash.normalized)?.altText == "i-TTL: -2.0, ±0")
        #expect(formatter.format(decoded[URL(fileURLWithPath: "/tmp/z50ii-speedlight-minus-two.NEF")]?.flash.normalized)?.altText == "i-TTL: ±0, -2.0")
    }
}

struct MetadataPersistenceTests {
    @Test
    func failureRemainsNonDuplicateEligibleAndRetryCompletesWithoutCardSource() async throws {
        let fixture = try await M3PipelineFixture(); defer { fixture.remove() }
        let failingWriter = LightroomXMPWriter(extractor: fixture.provider, failures: M3Failure(point: .validation))
        let failing = NEFMetadataPipeline(reader: fixture.provider, writer: failingWriter, persistence: fixture.history)

        let failed = try await failing.process(sessionID: fixture.session.id) { _ in }
        guard case let .recoverable(session, outcome) = failed else { Issue.record("Expected metadata recovery"); return }
        #expect(outcome.failureStage == .validation)
        #expect(!(try await fixture.history.containsCompleted(fixture.identity)))
        #expect(try await failing.recoverableSessions().map(\.id).contains(session.id))

        try FileManager.default.removeItem(at: fixture.sourceOnCard)
        let retry = NEFMetadataPipeline(reader: fixture.provider, writer: LightroomXMPWriter(extractor: fixture.provider), persistence: fixture.history)
        let retried = try await retry.process(sessionID: session.id) { _ in }
        guard case let .completed(completed) = retried else { Issue.record("Expected metadata-only retry to complete"); return }
        #expect(completed.status == .completed)
        #expect(try await fixture.history.containsCompleted(fixture.identity))
        #expect(try await retry.recoverableSessions().isEmpty)
        let persisted = try #require(await fixture.history.loadMetadataOutcome(attemptID: completed.attempts[0].id))
        #expect(persisted.exifToolVersion == "13.59-test")
        #expect(persisted.configVersion == "fixture-config")
    }

    @Test
    func relaunchRetriesInterruptedMetadataFromDestinationOnly() async throws {
        let fixture = try await M3PipelineFixture(); defer { fixture.remove() }
        try await fixture.history.beginMetadata(attemptID: fixture.session.attempts[0].id)
        try await fixture.history.transitionSession(id: fixture.session.id, status: .processingMetadata)
        try FileManager.default.removeItem(at: fixture.sourceOnCard)

        let relaunched = NEFMetadataPipeline(reader: fixture.provider, writer: LightroomXMPWriter(extractor: fixture.provider), persistence: fixture.history)
        #expect(try await relaunched.recoverableSessions().map(\.id).contains(fixture.session.id))
        guard case .completed = try await relaunched.process(sessionID: fixture.session.id, progress: { _ in }) else {
            Issue.record("Expected interrupted metadata to complete after relaunch")
            return
        }
        let reads = await fixture.provider.requestedBatches()
        #expect(reads.flatMap { $0 }.allSatisfy { $0.standardizedFileURL != fixture.sourceOnCard.standardizedFileURL })
        #expect(reads.flatMap { $0 }.contains(fixture.session.attempts[0].destinationURL.standardizedFileURL))
    }

    @Test
    func destinationNEFMetadataIsReadInOneBatch() async throws {
        let fixture = try await M3PipelineFixture(fileCount: 2); defer { fixture.remove() }
        let pipeline = NEFMetadataPipeline(reader: fixture.provider, writer: LightroomXMPWriter(extractor: fixture.provider), persistence: fixture.history)
        guard case .completed = try await pipeline.process(sessionID: fixture.session.id, progress: { _ in }) else {
            Issue.record("Expected batch metadata processing to complete")
            return
        }
        let reads = await fixture.provider.requestedBatches()
        #expect(reads.count == 1)
        #expect(reads.first?.count == 2)
        #expect(Set(reads[0]) == Set(fixture.session.attempts.map(\.destinationURL)))
    }
}

private actor M3MetadataProvider: NikonMetadataReading, EmbeddedXMPExtracting, MetadataToolVersionProviding {
    let packet: Data?
    private var reads: [[URL]] = []
    init(packet: Data?) { self.packet = packet }
    func readMetadata(for files: [URL]) -> [URL: NikonMetadata] {
        reads.append(files.map(\.standardizedFileURL))
        return Dictionary(uniqueKeysWithValues: files.map { ($0.standardizedFileURL, m3Metadata()) })
    }
    func extractEmbeddedXMP(from nefURL: URL) -> Data? { packet }
    func requestedBatches() -> [[URL]] { reads }
    func metadataToolVersions() -> MetadataToolVersions { MetadataToolVersions(exifTool: "13.59-test", configuration: "fixture-config") }
}

private struct M3Failure: XMPFailureInjecting { let point: XMPFailurePoint; func shouldFail(at point: XMPFailurePoint) -> Bool { self.point == point } }

private struct M3PipelineFixture {
    let root: URL; let sourceOnCard: URL; let history: SQLiteImportHistory; let session: CopySessionRecord; let identity: PrimaryCaptureIdentity; let provider: M3MetadataProvider
    init(fileCount: Int = 1) async throws {
        root = try m3Temp(); let card = root.appendingPathComponent("Card/DCIM/100NIKON"); try FileManager.default.createDirectory(at: card, withIntermediateDirectories: true)
        sourceOnCard = card.appendingPathComponent("image0.NEF")
        let metadata = m3Metadata(); identity = PrimaryCaptureIdentity(cameraSerialNumber: metadata.cameraSerialNumber!, shutterCount: metadata.shutterCount!, fileType: "NEF")
        let files = try (0..<fileCount).map { index -> ScannedFile in
            let source = card.appendingPathComponent("image\(index).NEF")
            try Data("verified-nef".utf8).write(to: source)
            return ScannedFile(sourceURL: source, dcimRelativePath: "100NIKON/image\(index).NEF", byteCount: 12, metadata: metadata)
        }
        let scan = CardScan(volume: MountedVolume(id: "card", name: "NIKON", mountURL: root.appendingPathComponent("Card")), dcimURL: card.deletingLastPathComponent(), files: files)
        let destination = root.appendingPathComponent("TEMP/session")
        let plan = ImportPlan(scan: scan, items: files.map { PlannedImportItem(file: $0, disposition: .new, attentionReason: nil) }, requiredBytes: 100, destinationPreview: destination)
        history = try SQLiteImportHistory(databaseURL: root.appendingPathComponent("history.sqlite"))
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
        let created = try await history.createSession(for: plan, destination: destination)
        for attempt in created.attempts {
            try FileManager.default.createDirectory(at: attempt.destinationURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data("verified-nef".utf8).write(to: attempt.destinationURL)
            try await history.transitionAttempt(id: attempt.id, status: .copyVerified, checksum: "fixture-sha-\(attempt.id)", error: nil)
        }
        try await history.transitionSession(id: created.id, status: .awaitingMetadata)
        session = try await history.loadSession(id: created.id)!
        provider = M3MetadataProvider(packet: m3EmbeddedPacket())
    }
    func remove() { try? FileManager.default.removeItem(at: root) }
}

private func m3Metadata(model: String = "NIKON Z 8", colorSpace: String = "sRGB", pictureControl: String = "Neutral", flashValues: [String: String] = [:], normalizedFlash: NormalizedNikonFlash? = nil) -> NikonMetadata {
    NikonMetadata(fileType: "NEF", cameraModel: model, cameraSerialNumber: "3001234", shutterCount: 42, captureTimestamp: "2026:07:27 12:00:00", captureSubseconds: "12", colorSpace: colorSpace, pictureControlName: pictureControl, flash: NikonFlashMetadata(values: flashValues, normalized: normalizedFlash))
}

private func m3Value(_ localName: String, in document: XMLDocument) throws -> String? {
    try document.nodes(forXPath: "//@*[local-name()='\(localName)'] | //*[local-name()='\(localName)']").first?.stringValue
}

private func m3ExactElements(_ localName: String, namespace: String, in document: XMLDocument) throws -> [XMLElement] {
    try document.nodes(forXPath: "//*[local-name()='\(localName)']").compactMap { $0 as? XMLElement }.filter { $0.uri == namespace }
}

private func m3Packet(owner: String?, extra: String = "") -> Data {
    let ownership = owner.map { "photoshop:SidecarForExtension='\($0)'" } ?? ""
    return Data("""
    <?xpacket begin='﻿' id='W5M0MpCehiHzreSzNTczkc9d'?>
    <x:xmpmeta xmlns:x='adobe:ns:meta/'><rdf:RDF xmlns:rdf='http://www.w3.org/1999/02/22-rdf-syntax-ns#'><rdf:Description xmlns:photoshop='http://ns.adobe.com/photoshop/1.0/' xmlns:crs='http://ns.adobe.com/camera-raw-settings/1.0/' \(ownership) \(extra)/></rdf:RDF></x:xmpmeta>
    <?xpacket end='w'?>
    """.utf8)
}

private func m3PacketWithLangAlt(owner: String, alt: String, extended: String, includeWrongNamespaceLookalike: Bool) -> Data {
    let lookalike = includeWrongNamespaceLookalike ? "<foo:AltTextAccessibility>Keep me</foo:AltTextAccessibility>" : ""
    return Data("""
    <?xpacket begin='﻿' id='W5M0MpCehiHzreSzNTczkc9d'?>
    <x:xmpmeta xmlns:x='adobe:ns:meta/'><rdf:RDF xmlns:rdf='http://www.w3.org/1999/02/22-rdf-syntax-ns#'><rdf:Description xmlns:photoshop='http://ns.adobe.com/photoshop/1.0/' xmlns:Iptc4xmpCore='http://iptc.org/std/Iptc4xmpCore/1.0/xmlns/' xmlns:foo='https://example.invalid/iptc-lookalike/' photoshop:SidecarForExtension='\(owner)'>
      <Iptc4xmpCore:AltTextAccessibility><rdf:Alt><rdf:li xml:lang='x-default'>\(alt)</rdf:li></rdf:Alt></Iptc4xmpCore:AltTextAccessibility>
      <Iptc4xmpCore:ExtDescrAccessibility><rdf:Alt><rdf:li xml:lang='x-default'>\(extended)</rdf:li></rdf:Alt></Iptc4xmpCore:ExtDescrAccessibility>
      \(lookalike)
    </rdf:Description></rdf:RDF></x:xmpmeta>
    <?xpacket end='w'?>
    """.utf8)
}

private func m3EmbeddedPacket() -> Data {
    Data("""
    <?xpacket begin='﻿' id='W5M0MpCehiHzreSzNTczkc9d'?>
    <x:xmpmeta xmlns:x='adobe:ns:meta/'><rdf:RDF xmlns:rdf='http://www.w3.org/1999/02/22-rdf-syntax-ns#'><rdf:Description xmlns:crd='http://ns.adobe.com/camera-raw-defaults/1.0/' crd:CameraProfile='Camera HLG Standard'/></rdf:RDF></x:xmpmeta>
    <?xpacket end='w'?>
    """.utf8)
}

private func m3Temp() throws -> URL {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent("NikonM3-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true); return url
}
