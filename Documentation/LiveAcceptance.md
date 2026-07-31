# Controlled live acceptance

This plan prepares a live acceptance run; it does not authorize one. Keep a backup of irreplaceable card contents. Stages C–E require explicit user authorization at the time they are run. Use only the Local source in Adobe Lightroom CC/Desktop, never Lightroom Classic or Copy to Cloud, for metadata verification.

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
2. Select Start Live Card Monitoring. Confirm an already-mounted approved card is reviewed immediately, or that the app displays Waiting for a Nikon card and continues monitoring until the card is mounted. Confirm a newly mounted Nikon card generates one local notification while the app is running, and that selecting it activates the app.
3. Verify totals and the new/previous/needs-attention counts, bytes required, and destination preview.
4. Confirm `NC_FLLST.DAT` and `._*` are absent and nested DCIM-relative paths are retained.

Expected: read-only detection and planning only. No dated destination folder, copy, sidecar change, or eject occurs.

Rollback/recovery: quit the app and remove the card manually in Finder if desired. No import state should need recovery because copy has not begun.

Evidence: plan screenshot, card identity, counts, and representative relative paths.

**MANDATORY STOP BEFORE COPY. Stage C requires fresh explicit authorization.**

## Stage C — controlled copy to an approved scratch destination, without ejection

Stage C uses the dedicated acceptance composition, never the ordinary production composition. It preserves the production scanner, identity planner, recoverable copy engine, Nikon metadata/XMP pipeline, validation, progress, recovery, and history semantics while changing only:

- destination: `~/Pictures/NikonCardImporter-Acceptance`;
- history: `~/Library/Application Support/Nikon Card Importer Acceptance/ImportHistory.sqlite`;
- ejection: structurally suppressed; no real `SafeEjector` is constructed and no explicit eject control is shown.

The acceptance directory is intentionally absent before the first authorized non-empty copy. Preflight checks Pictures conservatively and must not create the scratch root or a dated destination. Production TEMP and production history are not queried or reconciled by this composition.

### Stage C launch and pre-copy stop

The repository launcher is:

```zsh
cd "/path/to/Nikon Card Importer"
DEVELOPMENT_TEAM="your locally configured team identifier" \
  ./Scripts/launch-stage-c-acceptance.sh
```

The team value is supplied only to that shell invocation and must never be committed or added to the shared scheme. The launcher refuses a dirty working tree, prints the exact source HEAD, performs an `xcodebuild clean build` into its dedicated Derived Data location, strictly verifies the signature, and launches only that fresh product. It cannot accept an arbitrary or previously built app bundle.

Signed Debug builds are LLVM profile-instrumented. Before launch, the helper canonically resolves the dedicated Derived Data path, rejects any profile directory that resolves inside the project root, creates `<DerivedData>/ProfileData`, and supplies an absolute `LLVM_PROFILE_FILE=<DerivedData>/ProfileData/NikonCardImporter-%p-%m.profraw` only to the app process. It prints that exact pattern with the other safety evidence. No `default.profraw`, relative profile path, or other LLVM profiling output may enter the checkout.

The independent reviewer may additionally pin the expected checkpoint without storing it in the repository:

```zsh
DEVELOPMENT_TEAM="your locally configured team identifier" \
NIKON_STAGE_C_EXPECTED_HEAD="reviewer-supplied-full-commit-id" \
  ./Scripts/launch-stage-c-acceptance.sh
```

The helper fails before building when `DEVELOPMENT_TEAM` is absent and fails before launch when the optional expected HEAD differs. It prints the built HEAD, app path, scratch root, acceptance database, LLVM profile-output pattern, and suppressed ejection policy. It does not insert or mount a card, authorize monitoring, copy, or eject.

1. Launch with the helper only after the acceptance composition has passed independent review and the user has separately authorized the live Stage C run.
2. Before inserting a card or starting monitoring, confirm the persistent red `STAGE C ACCEPTANCE MODE` banner, exact scratch root, separate database, and `Automatic ejection disabled`.
3. Open About & Diagnostics and confirm `mode=acceptance`, the acceptance paths, and suppressed ejection policy.
4. Select Start Live Card Monitoring only when authorized. Confirm the one-time in-app acknowledgement states:
   - files will be copied to the acceptance scratch root;
   - a separate acceptance database is in use;
   - the card will not be ejected.
5. Insert and scan only the approved card. Confirm it plans as new against the separate acceptance history and that the destination preview is beneath the acceptance root.

**MANDATORY STOP BEFORE COPY. Reconfirm the approved card, scratch path, free space, automatic-eject suppression, and evidence plan. Do not select Start Import without explicit Stage C live-run authorization.**

### Authorized copy and metadata observation

1. Confirm the destination is the approved acceptance scratch location and contains no irreplaceable originals.
2. Include representative SDR NEF, BT.2100 HLG NEF, NEF/HIF same-basename pair, and flash/non-flash files.
3. Select Start Import and observe byte-copy progress separately from metadata progress.
4. Confirm the scratch root/dated folder is created only after Copy begins.
5. Confirm originals match source byte counts and SHA-256 evidence and no `.partial` remains after success.
6. Confirm completion explicitly says automatic ejection was suppressed and the card remains mounted.

Expected: transactional copy and metadata commits; completed state is not shown early. NEF/HIF pairs keep HIF-owned sidecars byte-for-byte unchanged.

Rollback/recovery: if interrupted, preserve the scratch destination and separate acceptance database. Use Resume or metadata-only Retry as presented; do not recopy a verified NEF for metadata recovery. Acceptance recovery screens never offer eject. Do not discard until evidence is captured.

Evidence: banner/diagnostics, acknowledgement, plan and destination preview, progress/finalization screenshots, destination listing, verification checksums, recovery state if exercised, completion suppression message, and confirmation that no Disk Arbitration request occurred.

**STOP AFTER STAGE C. Do not begin Lightroom verification or any ejection test without the next explicit authorization.**

## Stage D — Lightroom CC/Desktop metadata verification

1. Inspect staged sidecars before opening the staged originals in Lightroom Local.
2. For SDR NEF, verify no label is added and neutral new-sidecar initialization does not introduce unwanted crop/develop resets.
3. For BT.2100 HLG NEF, verify the `HLG` keyword, `aux:IsMergedHDR=True`, and `crs:HDREditMode=1` are present and camera-default `crd` fields were retained. For a newly created sidecar, also verify Version `18.4`, CompatibleVersion `285212672`, ProcessVersion `15.4`, HasSettings `True`, HasCrop `False`, and AlreadyApplied `False`; for an existing sidecar, verify unrelated edits and version fields were preserved.
4. For the NEF/HIF pair, verify NEF ownership selection and exact HIF-sidecar invariance.
5. Verify `AltTextAccessibility` and `ExtDescrAccessibility` are `rdf:Alt` language alternatives with `xml:lang="x-default"`; confirm two-line wireless flash text round-trips.
6. For files with normalized Nikon flash metadata, verify `flash` is present regardless of return-light status and the former `flash_ok` and `flash_misfire` keywords are absent. A file without normalized Nikon flash metadata receives no flash keyword.
7. Browse the approved scratch files through Lightroom CC/Desktop's Local source and confirm labels remain unmanaged, existing keywords remain intact, BT.2100 files show the `HLG` keyword and Lightroom HDR mode/badge, and flash/accessibility metadata is correct. Do not use Copy to Cloud or otherwise import the files into Lightroom's cloud library.
8. Rescan the same source and verify completed files are skipped. Select Copy Again for one approved file and verify the deliberate additional local copy is audited.

Expected: Lightroom CC/Desktop recognizes the managed metadata while existing unrelated edits remain intact. The second scan prevents duplicates and Copy Again remains explicit.

Rollback/recovery: close Lightroom without using Copy to Cloud or any import command. Do not use app history forgetting as a file-deletion mechanism; it never deletes staged files.

Evidence: before/after sidecar hashes for HIF, focused XMP property excerpts, Lightroom CC/Desktop screenshots, second-scan plan, and Copy Again history row.

**MANDATORY STOP BEFORE EJECT. Stage E is last and requires separate explicit authorization.**

## Stage E — exact-volume ejection

1. Confirm the approved card identity and mount path displayed by the app.
2. Ensure all copy/metadata/finalization activity is complete and card I/O leases are zero.
3. Authorize one explicit ejection test and observe unmount followed by eject.
4. Reinsert the card and exercise the no-new-files plan; confirm no destination/session is created, then separately authorize its explicit Eject Card action. After successful ejection, confirm the app returns to Ready for live card monitoring instead of showing an import-completion screen.
5. If an injected/controlled failure is part of the plan, verify Retry Eject revalidates exact identity and Finish Without Ejecting retains successful import history.

Expected: only the exact source volume is acted on; success/failure is persisted; an already removed card is nonfatal; no destination disk is selected by name inference.

Rollback/recovery: on failure, use Finish Without Ejecting and remove the card later through Finder, or Retry only after confirming exact identity. Never discard completed staged work because ejection failed.

Evidence: ejecting identity screen, completion/eject result, persisted eject-attempt history, and confirmation that no unrelated volume changed.

## Post-Stage-E — separately authorized two-card safety scenario

This scenario is not part of Stage E and requires its own explicit authorization. Keep Lightroom closed and use Local-only workflow terminology; no Lightroom or cloud operation is involved.

1. Record the stable volume ID and mount path for each of two approved Nikon cards, then connect both.
2. Confirm the app presents Multiple Nikon Cards and lists both cards by name, stable volume ID, and mount path. Identically named cards must remain visibly distinct.
3. Confirm no card is scanned, no plan or destination is created, and Copy, Copy Again, and Eject Card are all unavailable. Also verify that introducing a second card during plan construction or immediately before an authorized Copy/Eject returns to this fail-closed state without creating a destination, session, or eject attempt.
4. Remove one card physically. Confirm the next refresh scans only the remaining exact volume and produces only that card's normal read-only preview.
5. Stop before any copy or eject. If an explicit-eject check is separately authorized, reconfirm the remaining card's exact ID and normalized mount path immediately before the action and verify that only that volume changes while every unrelated volume remains mounted and unchanged.

Expected: ambiguity always fails closed. Removing one card resolves the ambiguity without allowing the removed or another same-named volume to substitute. Any separately authorized explicit eject remains exact-identity-bound.

Rollback/recovery: before an eject action, quit the app and remove cards manually through Finder if the displayed identities are unclear. On any mismatch, unexpected plan, or unexpected control, stop without copying or ejecting and preserve the evidence.

Evidence: screenshots of both-card identity rows and absent actions, mounted-volume identity records before and after removing one card, the single remaining card's preview, and—only when separately authorized—proof that an exact eject left unrelated volumes unchanged.
