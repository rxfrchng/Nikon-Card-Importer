# Nikon Card Importer architecture

The authoritative UML and sequence documents are:

- `Documentation/NikonCardImporter-UML.md`
- `Documentation/Nikon-Card-Import-Sequence.mmd`
- `Documentation/Nikon-Card-Copy-Recovery-Sequence.mmd`

This application stages originals for Adobe Lightroom CC/Desktop and cloud synchronization. Lightroom Classic catalogs and plugins are outside the architecture.

## Module boundaries

`App` is the composition root. It selects production, XCTest, preview, or fixture mode and owns release preflight. `AppUI` contains the observable coordinator and SwiftUI state presentations. `ImportDomain` contains value models, identity policy, planning, state, flash formatting, and ejection policy. Infrastructure modules own blocking and system-specific work:

- `CardInfrastructure`: mounted-volume adapter, scanner, card I/O lease policy, and Disk Arbitration ejector.
- `CopyInfrastructure`: resumable `.partial` transfer, checkpoints, SHA-256, verification, and atomic original replacement.
- `MetadataInfrastructure`: batched ExifTool invocation and normalized Nikon metadata.
- `XMPInfrastructure`: NEF sidecar ownership resolution, packet-preserving managed-field merge, validation, and atomic sidecar commit.
- `ImportPersistence`: SQLite schema/migrations, identities, sessions, attempts, metadata outcomes, reconciliation issues, and eject attempts.

Blocking filesystem, SQLite, ExifTool, hashing, and Disk Arbitration work is isolated from `MainActor`. `ImportDashboardModel` is `MainActor`-bound and coordinates domain/infrastructure actors.

## Bootstrap and preflight

`AppRuntimePolicy` produces one explicit mode:

- `production`: runs preflight, stops for explicit Start Live Card Monitoring authorization, then constructs live adapters only after all blocking checks pass;
- `xctest`: constructs an inert injected dashboard and starts neither preflight nor monitoring;
- `preview`: same live-service isolation as XCTest;
- `fixture`: selected with `NIKON_IMPORTER_FIXTURE_MODE=1`, also isolated from live services.

This boundary matters because the test target is app-hosted. Merely rendering `MainWindowView` under XCTest cannot construct a system volume provider loop, open the live database, reconcile real TEMP, or enumerate `/Volumes`.

Production preflight validates:

1. ExifTool exists and `-ver` succeeds.
2. Bundled `NikonFlash.config` is readable.
3. Existing `~/Pictures/TEMP`, or Pictures when TEMP is absent, reports writable. No probe file or dated directory is created.
4. SQLite Application Support storage opens and migrations complete. This can create/migrate the database, but does not inspect TEMP.
5. A Disk Arbitration session can be created. No disk object, unmount, or eject request is issued.
6. Removable-volume privacy guidance is displayed.

Failures are actionable and keep live monitoring stopped. Retry reruns preflight. Diagnostics expose only version/build, mode, prerequisite status, database path, and configured TEMP root.

## Scan and planning

The production monitor obtains mounted-volume descriptions and selects Nikon-named candidates. The scanner requires `DCIM`, recursively enumerates supported media, removes Nikon bookkeeping and AppleDouble files, preserves DCIM-relative paths, and requests metadata in batches. Planning is read-only and does not create the destination.

Completed primary identities use camera serial, shutter count, and file type. When primary evidence is unavailable, duplicate eligibility requires the complete fallback tuple plus checksum equality. Copy Again is explicit and retained as audit evidence.

## Transactional copy and recovery

The coordinator persists the session before transfer. Each item copies to a same-directory `.partial`, checkpoints progress, verifies byte count and SHA-256, then atomically commits the original. Pause, cancellation, removal, I/O failure, and verification failure preserve durable recovery state. Discard transactionally finalizes/removes the recoverable session and its eligible partial attempts; verified originals are not silently discarded.

Recovery revalidates the exact card identity and mount. Paused and recoverable states refresh card availability. Empty plans create no session or destination folder.

## Lightroom CC/Desktop NEF metadata

Only verified destination NEFs enter metadata processing. The ownership resolver examines both `basename.xmp` and `basename.nef_xmp` and trusts `photoshop:SidecarForExtension`, not filename shape. Dual NEF ownership is a recoverable conflict. HIF-owned sidecars are never changed; paired HIF invariance is SHA-256 validated.

Existing NEF-owned XMP is the baseline. New sidecars begin with the raw embedded XMP packet when present, retaining camera-default (`crd`) namespace values; otherwise a minimal valid packet is created. The writer merges only managed fields and preserves crop, Process Version, develop settings, unrelated properties, and packet structure as far as the XML mechanism allows.

Universal managed fields are Purple label, purple label color, NEF ownership, and compact flash accessibility text when applicable. Accessibility fields use `rdf:Alt` with exactly one `x-default` language item. New SDR sidecars receive neutral Camera Raw initialization. Nikon HLG is activated primarily by `ColorSpace = BT.2100`; Picture Control HLG is supporting evidence and Nikon ordinary HDR MakerNotes are not activation evidence. Existing HLG sidecars receive only activation plus universal fields, without resetting edits.

All writes use a same-directory temporary file, parse/read-back validation, and atomic replacement. Failure removes temporary output and leaves existing sidecars unchanged. Metadata failure is recoverable from the verified destination NEF without reading or recopying the card. An asset becomes complete and duplicate-eligible only after atomic XMP commit and successful history transaction.

## Finalization and ejection

The successful path is Review Plan → Preparing → Copying → Processing Metadata → Finalizing → Ejecting → Completed. SQLite finalization is authoritative. Automatic eject is permitted only when originals, required metadata, attempts, and session are complete and all card I/O leases are closed.

`SafeEjector` validates persistent volume identity and mount URL, then uses asynchronous macOS Disk Arbitration to unmount the correct whole volume and eject it. It never shells out to `diskutil` or chooses a disk by display name. Its coordinated operation state guarantees one continuation completion, blocks late callbacks after timeout/cancellation, and records unmount/eject results. Eject failure never rolls back a completed import.

Paused, cancelled, recoverable, verification-failed, metadata-incomplete, finalization-incomplete, and active-lease states suppress automatic ejection. Empty plans offer explicit exact-volume eject without a session/folder. Legacy rows without trustworthy mount evidence are never auto-ejected.

## Persistence and history

SQLite records capture identity and completion evidence, copy sessions/attempts/checkpoints, metadata outcomes, reconciliation attention, and every eject attempt. Relaunch restores recoverable copy/metadata work and completed-eject outcomes.

History can be searched and filtered for completion, recoverability, Copy Again, and seeded/reconciled records. Forget removes selected database history and duplicate eligibility only after confirmation; it never deletes staged originals, sidecars, TEMP folders, or card files, and active/recoverable records cannot be forgotten.

TEMP reconciliation is idempotent and uses the same identity and safe NEF metadata pipeline as import. Missing or unsafe evidence remains visible as History Needs Attention and non-duplicate-eligible.

## Safety and verification boundary

Automated tests use temporary directories and injected metadata, volume, filesystem, persistence, and Disk Arbitration adapters. They must not depend on a mounted card, the user’s TEMP tree, TCC approval, or a production app launch. Live stages are deliberately separated in [LiveAcceptance.md](LiveAcceptance.md), with authorization stop points before copy and eject.
