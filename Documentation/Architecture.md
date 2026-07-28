# Architecture source

This scaffold is based on Codex tasks:

- `019f7b69-df6f-7a41-935e-7c5a07487564`
- `019f9bed-1f89-7960-bced-3756410c8fb3`

The authoritative UML documents remain in `Documentation` during the design synchronization pass.

The application is specifically for Adobe Lightroom CC/Desktop and its cloud library, not Lightroom Classic.

## Implemented milestone

Milestone 1 contains only the read-only scan and planning path:

1. Poll mounted volumes for Nikon-named cards.
2. Validate `DCIM` and enumerate supported media.
3. Reject `NC_FLLST.DAT` and `._*` before metadata inspection.
4. Batch-read identity, HLG, and Nikon flash fields through ExifTool.
5. Query SQLite import history using primary identity or checksum-confirmed fallback identity.
6. Render an import-plan preview without creating the destination.

No copy engine, XMP writer, recovery coordinator, or ejector is connected in this milestone.
