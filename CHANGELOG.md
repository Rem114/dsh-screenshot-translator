# Changelog

## Unreleased

- Keep Japanese lookup ranges tied to word spans instead of expanding hover and double-click selections across a contiguous run of text.
- Resolve segmented Japanese surfaces through local Yomitan dictionary forms, including stems such as `使` → `使う`.
- Prefer complete dictionary-backed inflections such as `使わず` and verb stems such as `渡さ` over shorter kana suffix entries.
- Capture the native WinForms double-click message directly and correct the selection after the control finishes its word-selection handling.
- Populate the word tab from local dictionary results when the model returns no word entries, avoiding a false partial-analysis warning.
- Add offline speech playback through installed Windows voices, preferring Japanese dictionary readings.
- Move recent translations into a right-side drawer so the settings page stays compact.
- Save model changes immediately from the settings page and wait for stored settings before serving status or capture requests.
- Turn the model label in the result window into a grouped quick-switch menu for future screenshots.
- Rebuild the word panel around Yomitan's display hierarchy and its installed `26.11.25.0` styles: a two-times-size headword with a 0.75-times reading, compact part-of-speech tags, numbered sense headings, readable body text, example indentation, and translation provenance.
- Render dictionary sources as native rounded capsule controls with centered labels, positioned on the same left-aligned row immediately after the part-of-speech tag, instead of rectangular RTF highlighting.
- Preserve SGKK's sibling example spans as separate Japanese and Chinese lines, then style Japanese examples in green and their Chinese translations in blue with consistent indentation.
- Use the OALD bundle's bundled stylesheet cues for bold Chinese definitions, pattern colors, and quiet metadata while keeping Japanese-specific system fonts.
- Preserve supplementary-plane CJK characters while removing only the Yomitan audio and link icons that the result font cannot draw.
- Suppress duplicate Japanese headword-and-reading lines only when they match the dictionary's recorded reading, avoiding false removal of normal example text.
- Render the Yomitan-style word document consistently for the initial result, hover and selection lookups, and every font-size update.
- Replace the result-window header actions with standard minimize, maximize or restore, and close controls, and move the interaction-settings gear to the lower-left footer.
- Replace the minimized result strip with a draggable circular topmost Google Translate icon at the result window's original position; left-click restores at the icon's current position and right-click exposes restore and close actions.
- Restore a maximized result window under the pointer when its title bar is dragged, then continue normal movement.
- Verify the controls with the real WinForms smoke at normal and 160% font scales, including maximize-drag restore, minimize-from-maximized restore, original-position placement, circular-icon dragging, restore-at-dragged-position, background updates in the DPI-scaled icon window, region-shape checks, resize-edge suppression, footer geometry, and circular-window restoration.
- Verify the Yomitan-style word document with the real WinForms helper at normal and 160% font scales, including single-value meanings, Chinese labels, example bullets, same-row rounded dictionary tags, Japanese example and translation line pairs, hover and selection lookups, and responsive recomposition.
- Rebuild the installed SGKK dictionary index from its unchanged original ZIP so the corrected structured-content separators and canonical reading metadata apply without changing its enabled state or priority.
- Andy approved the real-environment test result and PR merge on 2026-12-03.
- Retry transient Windows sharing violations when atomically replacing result files.
- Clear stale hover lookups when the pointer leaves the pinned source text.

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
