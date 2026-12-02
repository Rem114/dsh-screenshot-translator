# Changelog

## 2026-12-02 — v1.0.1

- Include the complete ECDICT MIT license text in the packed plugin.
- Persist deletion of a bundled dictionary so a later plugin version cannot silently restore it.
- Re-import a bundled dictionary when its recorded index no longer exists.
- Ignore runtime bundled-dictionary import markers in Git.

## 2026-12-02 — v1.0.0

Initial standalone release.

- Extracted screenshot translation from `dsh-control-panel` into its own DSH bundle.
- Added a persistent Windows screenshot helper with configurable global hotkeys.
- Added one result window with pinned source text and translation, word lookup, and meaning breakdown tabs.
- Added DSH model selection with image-capability filtering.
- Added Yomitan ZIP, ECDICT CSV, and ECDICT SQLite imports.
- Bundled ECDICT under its MIT license and imported it into the local SQLite index on first use.
- Added language-aware dictionary routing and Japanese dictionary-form lookup.
- Added editable additional prompt rules, hover lookup, selection lookup, and response font scaling.
- Added iOS-style rounded controls and scalable result-window layout through 160% text size.
- Excluded the proprietary Shogakukan Japanese-Chinese dictionary and all local runtime indexes.
