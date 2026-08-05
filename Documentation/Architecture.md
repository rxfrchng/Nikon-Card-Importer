# Nikon Card Importer architecture

The authoritative UML and sequence documents are:

- `Documentation/NikonCardImporter-UML.md`
- `Documentation/Nikon-Card-Import-Sequence.mmd`
- `Documentation/Nikon-Card-Copy-Recovery-Sequence.mmd`

This application stages originals for local browsing in Adobe Lightroom CC/Desktop. Any later Copy to Cloud action is outside the application and acceptance workflow; Lightroom Classic catalogs and plugins are also outside the architecture.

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
- `acceptance`: available only when `NIKON_IMPORTER_MODE=acceptance` is paired with the exact documented Stage C acknowledgement argument; it uses the production pipeline with isolated storage and structural ejection suppression;
- `xctest`: constructs an inert injected dashboard and starts neither preflight nor monitoring;
- `preview`: same live-service isolation as XCTest;
- `fixture`: selected with `NIKON_IMPORTER_FIXTURE_MODE=1`, also isolated from live services.

Partial or invalid acceptance activation fails closed before preflight or live monitoring and shows an actionable error. Acceptance is never inferred from Debug configuration, Xcode launch, directory existence, XCTest, Preview, or fixture mode. XCTest, Preview, and fixture isolation take precedence even if acceptance flags are present.

This boundary matters because the test target is app-hosted. Merely rendering `MainWindowView` under XCTest cannot construct a system volume provider loop, open either live database, reconcile a real destination, or enumerate `/Volumes`.

Live storage is selected once at composition:

| Mode | Destination root | SQLite history | Ejection capability |
|---|---|---|---|
| Production | `~/Pictures/TEMP` | `~/Library/Application Support/Nikon Card Importer/ImportHistory.sqlite` | Production automatic and explicit safe ejection |
| Stage C acceptance | `~/Pictures/NikonCardImporter-Acceptance` | `~/Library/Application Support/Nikon Card Importer Acceptance/ImportHistory.sqlite` | Automatic and explicit ejection suppressed |

The roots are resolved from `FileManager.homeDirectoryForCurrentUser`; no username is embedded. Production and acceptance histories are never copied, seeded into one another, or cross-queried. Acceptance therefore evaluates an approved card independently without weakening production duplicate history.

Production preflight validates:

1. ExifTool exists and `-ver` succeeds.
2. Bundled `NikonFlash.config` is readable.
3. The active destination root, or Pictures when that root is absent, reports writable. No probe file, destination root, or dated directory is created.
4. Only the active mode’s SQLite Application Support storage opens, migrations complete, and the probe handle closes deterministically. This can create/migrate the selected database, but does not inspect either destination tree.
5. A Disk Arbitration session can be created. No disk object, unmount, or eject request is issued.
6. Removable-volume privacy guidance is displayed.

Failures are actionable and keep live monitoring stopped. Retry reruns preflight. Diagnostics expose only version/build, mode, prerequisite status, active database path, configured destination root, and ejection policy.

Acceptance mode adds a persistent red `STAGE C ACCEPTANCE MODE` banner across readiness, monitoring, planning, copy, metadata, recovery, and completion. Before monitoring, a one-time confirmation states the exact scratch root, separate database, and that the card will not be ejected. Copy cannot become available until this acknowledgement has allowed monitoring and a non-empty plan has been built.

## Scan and planning

The production monitor obtains the complete set of Nikon-named mounted-volume descriptions. When Start Live Card Monitoring is selected, it first establishes the already-mounted set as its notification baseline and reviews that set immediately. Zero candidates presents Waiting for a Nikon card while monitoring continues. A Nikon volume mounted later generates a local notification while the app is running; the initial already-mounted set does not generate a notification, and selecting the notification activates the app. Source selection fails closed: exactly one candidate may enter scanning, and more than one candidate presents an explicit Multiple Nikon Cards state without scanning any card. That state clears the actionable source and plan, lists every candidate by display name, stable volume ID, and mount path, and offers no Start Import, Copy Again, or Eject action. The user must remove all but one card; there is no card picker. Every refresh re-evaluates the complete set, so a changed ambiguous set updates the list, two-to-zero returns to waiting, and two-to-one scans only the remaining card. Duplicate display names never collapse identities.

The scanner requires `DCIM`, recursively enumerates supported media, removes Nikon bookkeeping and AppleDouble files, preserves DCIM-relative paths, and requests metadata in batches. Planning is read-only and does not create the destination. A plan is published only after a post-scan refresh still reports exactly one Nikon volume matching the scanned source by stable ID and normalized mount path. Copy and empty-plan Eject repeat that same complete-set revalidation immediately before any session, destination, eject-attempt, or ejector side effect. Zero cards returns to waiting, multiple cards enters the fail-closed state, and a different sole identity is rejected for a fresh review. Paused and recoverable work remains a separate exact-source path: it searches the entire detected set only for the recorded `sourceVolumeID`, and another Nikon volume can never substitute for that source.

Completed primary identities use camera serial, shutter count, and file type. When primary evidence is unavailable, duplicate eligibility requires the complete fallback tuple plus checksum equality. Copy Again is explicit and retained as audit evidence.

## Transactional copy and recovery

The coordinator persists the session before transfer. Each item copies to a same-directory `.partial`, checkpoints progress, verifies byte count and SHA-256, then atomically commits the original. Pause, cancellation, removal, I/O failure, and verification failure preserve durable recovery state. Discard transactionally finalizes/removes the recoverable session and its eligible partial attempts; verified originals are not silently discarded.

Recovery revalidates the exact card identity and mount. Paused and recoverable states refresh card availability. Empty plans create no session or destination folder.

## Lightroom CC/Desktop NEF metadata

Only verified destination NEFs enter metadata processing. The ownership resolver examines both `basename.xmp` and `basename.nef_xmp` and trusts `photoshop:SidecarForExtension`, not filename shape. Dual NEF ownership is a recoverable conflict. HIF-owned sidecars are never changed; paired HIF invariance is SHA-256 validated.

Existing NEF-owned XMP is the baseline. New sidecars begin with the raw embedded XMP packet when present, retaining camera-default (`crd`) namespace values; otherwise a minimal valid packet is created. The writer merges only managed fields and preserves crop, Process Version, develop settings, unrelated properties, and packet structure as far as the XML mechanism allows.

Universal managed fields are NEF ownership and compact flash accessibility text when applicable. Labels are not managed: existing `xmp:Label` and `photoshop:LabelColor` values are preserved, and new sidecars receive no label. Accessibility fields use `rdf:Alt` with exactly one `x-default` language item. For TTL flash records, the Nikon metadata adapter normalizes camera-side flash compensation separately from Speedlight/group compensation; its bundled FlashInfo 0301 correction supplies the camera value for Z8, Z6III, and Z50II files that do not expose the older MakerNote field. Every new SDR sidecar receives neutral Camera Raw initialization. A Nikon `ColorSpace = BT.2100` value appends `HLG` once to the existing `dc:subject` keyword bag and enables Lightroom HDR with `aux:IsMergedHDR=True` and `crs:HDREditMode=1`. A newly created BT.2100 sidecar also initializes `crs:Version=18.4`, `crs:CompatibleVersion=285212672`, `crs:ProcessVersion=15.4`, `crs:HasSettings=True`, `crs:HasCrop=False`, and `crs:AlreadyApplied=False`; an existing sidecar receives only the two activation fields so unrelated edits and versions remain intact. Picture Control HLG and Nikon ordinary HDR MakerNotes do not add the keyword or activate HDR. A successfully normalized Nikon flash record appends `flash` once, independent of return-light status, and replaces the importer’s former `flash_ok` and `flash_misfire` keywords. No normalized Nikon flash record adds no flash keyword. Other existing keyword values are preserved.

All writes use a same-directory temporary file, parse/read-back validation, and atomic replacement. Failure removes temporary output and leaves existing sidecars unchanged. Metadata failure is recoverable from the verified destination NEF without reading or recopying the card. An asset becomes complete and duplicate-eligible only after atomic XMP commit and successful history transaction.

## Finalization and ejection

The successful path is Review Plan → Preparing → Copying → Processing Metadata → Finalizing → Ejecting → Completed. SQLite finalization is authoritative. Automatic eject is permitted only when originals, required metadata, attempts, and session are complete and all card I/O leases are closed.

Workflow media ownership follows the case-insensitive source filename extension. In particular, every `.NEF` source requires the NEF sidecar pipeline even when ExifTool descriptively reports `FileType=NRW` for Nikon High Efficiency data; that raw ExifTool value never changes identity, ownership, persistence, or completion requirements.

`SafeEjector` validates persistent volume identity and mount URL, then uses asynchronous macOS Disk Arbitration to unmount the correct whole volume and eject it. It never shells out to `diskutil` or chooses a disk by display name. Its coordinated operation state guarantees one continuation completion, blocks late callbacks after timeout/cancellation, and records unmount/eject results. Eject failure never rolls back a completed import.

Paused, cancelled, recoverable, verification-failed, metadata-incomplete, finalization-incomplete, and active-lease states suppress automatic ejection. Empty plans offer explicit exact-volume eject without a session/folder. After that explicit eject succeeds, live monitoring stops and the app returns to the Ready for live card monitoring startup screen; it does not present an import-completion screen. Legacy rows without trustworthy mount evidence are never auto-ejected.

The Stage C acceptance composition never constructs a real `SafeEjector`. Its coordinator-level capability policy also rejects automatic, empty-plan, recovery, and retry ejection paths when a spy is injected. After successful transactional finalization it records `suppressedAcceptance`, presents completion with “the card remains mounted,” and makes no Disk Arbitration call. All explicit eject controls are absent in acceptance mode. Production ejection behavior is unchanged.

## Persistence and history

SQLite records capture identity and completion evidence, copy sessions/attempts/checkpoints, metadata outcomes, reconciliation attention, and every eject attempt. Relaunch restores recoverable copy/metadata work and unresolved eject outcomes. Resolved successful completions remain available in History but do not replace the live waiting screen.

History can be searched and filtered for completion, recoverability, Copy Again, and seeded/reconciled records. Forget removes selected database history and duplicate eligibility only after confirmation; it never deletes staged originals, sidecars, TEMP folders, or card files, and active/recoverable records cannot be forgotten.

TEMP reconciliation is idempotent and uses the same identity and safe NEF metadata pipeline as import. Missing or unsafe evidence remains visible as History Needs Attention and non-duplicate-eligible.

## Safety and verification boundary

Automated tests use temporary directories and injected metadata, volume, filesystem, persistence, and Disk Arbitration adapters. They must not depend on a mounted card, either real destination tree, TCC approval, or a production/acceptance app launch. Live stages are deliberately separated in [LiveAcceptance.md](LiveAcceptance.md), with authorization stop points before copy and eject.

The auditable launcher is `Scripts/launch-stage-c-acceptance.sh`. It requires a caller-supplied `DEVELOPMENT_TEAM`, refuses a dirty source tree, prints the exact reviewed HEAD, optionally enforces a reviewer-supplied `NIKON_STAGE_C_EXPECTED_HEAD`, and performs a clean signed build in dedicated Derived Data. It strictly verifies and launches only that newly built product; arbitrary or stale app-bundle reuse is not supported. Because signed Debug builds are LLVM profile-instrumented, the launcher canonically resolves `<DerivedData>/ProfileData`, rejects it if it is equal to or contained by the project root (including traversal and symlink aliases), creates it before launch, and supplies the absolute `LLVM_PROFILE_FILE=<DerivedData>/ProfileData/NikonCardImporter-%p-%m.profraw` only to the app process. The exact pattern is printed as policy evidence, and no default or relative LLVM profiling output may enter the checkout. The launcher also prints the active scratch root/database/ejection policy and supplies the paired activation only to that process. It stores no team identifier, credential, username, environment flag, argument, commit hash, or scheme change in the repository.
