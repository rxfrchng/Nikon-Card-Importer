# Nikon Card Importer

Native macOS SwiftUI application scaffold for the Nikon card-import workflow designed in the referenced Codex tasks.

Milestone 1 implements a read-only card scanner and import-plan preview. It detects mounted Nikon volumes, validates and enumerates `DCIM`, reads metadata in ExifTool batches, reconciles completed originals from existing TEMP folders into SQLite history, and previews new/previous/needs-attention classifications without copying, modifying, or ejecting the card.

Copying, Lightroom sidecar writing, recovery, and ejection remain intentionally unimplemented.

## Project layout

- `NikonCardImporter/App` — application entry point and composition root
- `NikonCardImporter/AppUI` — SwiftUI screens and presentation state
- `NikonCardImporter/ImportDomain` — identities, plans, policies, and workflow state
- `NikonCardImporter/ImportPersistence` — SQLite history, migrations, and checkpoints
- `NikonCardImporter/CardInfrastructure` — card monitoring, scanning, and safe ejection
- `NikonCardImporter/CopyInfrastructure` — recoverable copying, hashing, and atomic commits
- `NikonCardImporter/MetadataInfrastructure` — ExifTool and Nikon metadata adapter
- `NikonCardImporter/XMPInfrastructure` — Lightroom CC/Desktop sidecar resolution and writing
- `NikonCardImporter/Resources` — application resources
- `NikonCardImporterTests` — unit and integration test home
- `Documentation` — implementation notes and architecture references
