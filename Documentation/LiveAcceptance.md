# Controlled live acceptance

This plan prepares a live acceptance run; it does not authorize one. Keep a backup of irreplaceable card contents. Stages C–E require explicit user authorization at the time they are run. Use Adobe Lightroom CC/Desktop, never Lightroom Classic, for metadata verification.

## Evidence conventions

For each stage, capture the app version/build and mode from About & Diagnostics, screenshots of the relevant state, and concise written results. Do not include raw private image metadata in general diagnostics. Record exact filenames only in the private acceptance record when needed.

## Stage A — launch and preflight only

Prerequisite: no Nikon card connected. Do not open or scan the real TEMP tree manually.

1. Build/run a consistently signed Debug or Release app from Xcode.
2. Confirm the preflight checks ExifTool/version, NikonFlash.config, destination-parent capability, SQLite migration readiness, Disk Arbitration availability, and privacy guidance.
3. Open About & Diagnostics and confirm version/build, production mode, configured database, and TEMP root.
4. Stop on Ready for Live Card Monitoring; do not select Start Live Card Monitoring in Stage A.

Expected: preflight passes or presents an actionable failure; no Removable Volumes prompt is expected before monitoring needs volume access; no dated TEMP import folder is created; no disk operation occurs.

Rollback/recovery: quit the app. If database readiness failed, preserve the database and error before changing permissions. Retry only after the cause is understood.

Evidence: diagnostics text, preflight screenshot, and a note confirming no card was connected.

**STOP. Obtain authorization before inserting a Nikon card for Stage B.**

## Stage B — read-only detection and plan review

1. Insert the approved Nikon card and respond deliberately to any macOS Removable Volumes prompt.
2. Select Start Live Card Monitoring, then confirm the exact card name/identity and `DCIM` plan.
3. Verify totals and the new/previous/needs-attention counts, bytes required, and destination preview.
4. Confirm `NC_FLLST.DAT` and `._*` are absent and nested DCIM-relative paths are retained.

Expected: read-only detection and planning only. No dated destination folder, copy, sidecar change, or eject occurs.

Rollback/recovery: quit the app and remove the card manually in Finder if desired. No import state should need recovery because copy has not begun.

Evidence: plan screenshot, card identity, counts, and representative relative paths.

**MANDATORY STOP BEFORE COPY. Stage C requires fresh explicit authorization.**

## Stage C — controlled copy to an approved scratch destination, without ejection

Do not begin this stage with the ordinary production composition: it targets the configured Pictures/TEMP root and automatically ejects after a successful finalized import. Before Stage C is authorized, independently review and approve a dedicated acceptance composition that injects the scratch destination and suppresses automatic ejection while leaving all copy/XMP/history rules intact. If that control is not approved, Stage C remains blocked.

1. Confirm the destination is an approved fixture/scratch location and not irreplaceable existing originals.
2. Include representative SDR NEF, BT.2100 HLG NEF, NEF/HIF same-basename pair, and flash/non-flash files.
3. Start Copy and observe byte-copy progress separately from metadata progress.
4. Confirm the approved acceptance composition reports scratch destination and automatic-eject suppression before copying. Do not improvise around the ejection policy.
5. Confirm originals match source byte counts and SHA-256 evidence and no `.partial` remains after success.

Expected: transactional copy and metadata commits; completed state is not shown early. NEF/HIF pairs keep HIF-owned sidecars byte-for-byte unchanged.

Rollback/recovery: if interrupted, preserve the scratch destination and database. Use Resume or metadata-only Retry as presented; do not recopy a verified NEF for metadata recovery. Do not discard until evidence is captured.

Evidence: progress/finalization screenshots, destination listing, verification checksums, recovery state if exercised, and confirmation that no eject was requested.

## Stage D — Lightroom CC/Desktop metadata verification

1. Inspect staged sidecars before Lightroom import.
2. For SDR NEF, verify Purple label and neutral new-sidecar initialization without unwanted crop/develop resets.
3. For BT.2100 HLG NEF, verify `aux:IsMergedHDR=True`, `crs:HDREditMode=1`, required new-sidecar versions, and retained camera-default `crd` fields.
4. For the NEF/HIF pair, verify NEF ownership selection and exact HIF-sidecar invariance.
5. Verify `AltTextAccessibility` and `ExtDescrAccessibility` are `rdf:Alt` language alternatives with `xml:lang="x-default"`; confirm two-line wireless flash text round-trips.
6. Import the approved scratch files into Lightroom CC/Desktop and confirm Purple label, HLG behavior without a Legacy Settings warning, and expected accessibility text.
7. Rescan the same source and verify completed files are skipped. Select Copy Again for one approved file and verify deliberate reimport is audited.

Expected: Lightroom CC/Desktop recognizes the managed metadata while existing unrelated edits remain intact. The second scan prevents duplicates and Copy Again remains explicit.

Rollback/recovery: remove only the test imports from Lightroom if desired according to the acceptance plan. Do not use app history forgetting as a file-deletion mechanism; it never deletes staged files.

Evidence: before/after sidecar hashes for HIF, focused XMP property excerpts, Lightroom CC/Desktop screenshots, second-scan plan, and Copy Again history row.

**MANDATORY STOP BEFORE EJECT. Stage E is last and requires separate explicit authorization.**

## Stage E — exact-volume ejection

1. Confirm the approved card identity and mount path displayed by the app.
2. Ensure all copy/metadata/finalization activity is complete and card I/O leases are zero.
3. Authorize one explicit ejection test and observe unmount followed by eject.
4. Reinsert the card and exercise the no-new-files plan; confirm no destination/session is created, then separately authorize its explicit Eject Card action.
5. If an injected/controlled failure is part of the plan, verify Retry Eject revalidates exact identity and Finish Without Ejecting retains successful import history.

Expected: only the exact source volume is acted on; success/failure is persisted; an already removed card is nonfatal; no destination disk is selected by name inference.

Rollback/recovery: on failure, use Finish Without Ejecting and remove the card later through Finder, or Retry only after confirming exact identity. Never discard completed staged work because ejection failed.

Evidence: ejecting identity screen, completion/eject result, persisted eject-attempt history, and confirmation that no unrelated volume changed.
