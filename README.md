# Nikon Card Importer

Nikon Card Importer is a native macOS SwiftUI staging application for local browsing in Adobe Lightroom CC/Desktop. It safely discovers Nikon cards, previews an import plan, performs verified recoverable copies into `~/Pictures/TEMP`, writes Lightroom-compatible NEF XMP metadata, records durable history, and ejects the exact source card only after a completed import. Uploading or importing files into Lightroom's cloud library is outside the application workflow.

It does not automate Lightroom, use an Adobe cloud API, integrate with Lightroom Classic, delete card files, or format cards.

## Implemented workflow

Milestones 1–4 provide:

- read-only Nikon volume detection and `DCIM` validation;
- supported-file enumeration with DCIM-relative paths and exclusion of `NC_FLLST.DAT` and `._*`;
- batched ExifTool identity, BT.2100 color-space, and Nikon flash metadata reads;
- import planning against persistent SQLite history, including checksum-confirmed fallback identity and audited Copy Again;
- resumable `.partial` copies, SHA-256 verification, atomic original commits, pause/cancel, and recovery;
- packet-preserving NEF sidecar selection and atomic XMP writes for Lightroom CC/Desktop;
- preserved existing labels and keywords, an `HLG` keyword plus Lightroom HDR activation for Nikon BT.2100 captures, a `flash` keyword for captures with normalized Nikon flash metadata, structured IPTC accessibility language alternatives, and compact Nikon flash descriptions;
- metadata-only recovery from the verified destination NEF without rereading the card;
- transactional finalization, exact-volume Disk Arbitration unmount/eject, persisted eject attempts, retry, and Finish Without Ejecting;
- searchable/filterable import history, safe history forgetting, and idempotent TEMP reconciliation.

Milestone 5 adds release preflight, explicit production/test/preview composition, privacy metadata, diagnostics, and the controlled live-acceptance plan. It does not authorize or run a live acceptance test.

## Prerequisites

- macOS 15 or later and Xcode with the macOS 15 SDK or later.
- ExifTool installed and executable at `/usr/local/bin/exiftool`, `/opt/homebrew/bin/exiftool`, or `/usr/bin/exiftool`.
- `NikonCardImporter/Resources/NikonFlash.config` and the `Assets.xcassets` app icon catalog included in the application Resources build phase.
- A writable Pictures directory. The app stages imports below `~/Pictures/TEMP`.
- Writable Application Support storage for `ImportHistory.sqlite`.
- Removable Volumes access when macOS requests it during an authorized production card scan.

The generated Info.plist uses the tracked public default bundle identifier `com.rxfrchng.NikonCardImporter` and includes `NSRemovableVolumesUsageDescription`. The project does not hard-code an Apple Development team. Choose a stable local development team in Xcode if stable signing/TCC identity is required. Ad-hoc CLI builds can receive changing signatures and should not be treated as a stable privacy identity.

### Local bundle identifier override

Developers who need to preserve an existing macOS privacy identity can create the ignored file `Configuration/LocalBundleIdentifiers.xcconfig`:

```xcconfig
NIKON_APP_BUNDLE_IDENTIFIER = com.example.NikonCardImporter
NIKON_TEST_BUNDLE_IDENTIFIER = com.example.NikonCardImporterTests
```

An ignored override can preserve an existing identifier on a developer's machine; clean clones and GitHub use the tracked `com.rxfrchng` defaults. Changing the identifier creates a different macOS privacy identity and can cause macOS to request permissions again.

## Build and test

Debug build:

```sh
xcodebuild -project NikonCardImporter.xcodeproj -scheme NikonCardImporter -configuration Debug -derivedDataPath /private/tmp/NikonCardImporter-Debug CODE_SIGNING_ALLOWED=NO build
```

Release build:

```sh
xcodebuild -project NikonCardImporter.xcodeproj -scheme NikonCardImporter -configuration Release -derivedDataPath /private/tmp/NikonCardImporter-Release CODE_SIGNING_ALLOWED=NO build
```

Exact automated-test command:

```sh
xcodebuild -project NikonCardImporter.xcodeproj -scheme NikonCardImporter -configuration Debug -derivedDataPath /private/tmp/NikonCardImporter-Tests CODE_SIGNING_ALLOWED=NO test
```

The unit-test bundle is app-hosted, but the composition root detects XCTest before rendering the dashboard. It supplies an inert, injected dashboard and suppresses both production preflight and live card monitoring. Tests therefore do not enumerate `/Volumes`, inspect the user’s TEMP tree, or request Removable Volumes permission. Preview and `NIKON_IMPORTER_FIXTURE_MODE=1` use the same live-service isolation policy.

## First launch and preflight

Before monitoring begins, production mode checks ExifTool/version, the bundled Nikon configuration, destination-parent capability, SQLite open/migration readiness, Disk Arbitration session availability, and privacy guidance. Blocking work runs outside `MainActor`. The check never scans a card or TEMP contents, creates a dated import folder, or issues a disk operation. SQLite may create or migrate the application database, which is the sole intentional preflight persistence action. After success, the app stops on a readiness screen; mounted-volume enumeration begins only when the user selects Start Live Card Monitoring. Monitoring immediately reviews already-mounted Nikon volumes, otherwise shows Waiting for a Nikon card, and then notifies the user when a Nikon volume is mounted while the app remains running. Resolved historical completions stay in History and are not restored over the waiting screen.

About & Diagnostics displays version/build, mode, ExifTool/config status, the database location, and the configured TEMP root. Copy Diagnostics contains only those displayed values; it never includes image metadata.

## Controlled live acceptance

Follow [Documentation/LiveAcceptance.md](Documentation/LiveAcceptance.md). The short safety sequence is:

1. Run launch/preflight only, with no Nikon card connected.
2. Stop and review the evidence before inserting a card.
3. Authorize read-only card detection and review the plan.
4. **Stop before Copy.** Stages involving copy or metadata require explicit authorization at the time.
5. Verify staged XMP and Lightroom CC/Desktop behavior.
6. **Stop before Eject.** Ejection is tested last and requires separate explicit authorization.

## Project layout

- `NikonCardImporter/App` — entry point, bootstrap policy, preflight, and diagnostics models
- `NikonCardImporter/AppUI` — SwiftUI workflow and presentation state
- `NikonCardImporter/ImportDomain` — identities, plans, policies, and workflow state
- `NikonCardImporter/ImportPersistence` — SQLite history, migrations, recovery, metadata, and eject audit
- `NikonCardImporter/CardInfrastructure` — monitoring, scanning, exact-volume safe ejection
- `NikonCardImporter/CopyInfrastructure` — recoverable copying, hashing, and atomic commits
- `NikonCardImporter/MetadataInfrastructure` — ExifTool/Nikon metadata boundary
- `NikonCardImporter/XMPInfrastructure` — Lightroom CC/Desktop NEF-sidecar ownership and writing
- `NikonCardImporter/Resources` — bundled Nikon ExifTool configuration
- `NikonCardImporterTests` — fixture and temporary-directory tests
- `Documentation` — architecture and controlled acceptance guidance

## License and trademarks

The source code and original project documentation are available under the [MIT License](LICENSE).

This is an independent, unofficial project and is not affiliated with or endorsed by Nikon Corporation or Adobe. Nikon, the Nikon logo, Adobe, and Lightroom are trademarks of their respective owners. The MIT License grants no trademark rights.
