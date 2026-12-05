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
- Separate OCR from translation and explanation with independent model settings. Existing model settings remain compatible by using the previous model as the default for both routes.
- Add separate OCR and analysis model selectors to the result footer. OCR changes rerun recognition on the current screenshot; analysis changes regenerate translation and explanation from the retained recognized text.
- Defer word definitions until hover or selection, then query only the chosen word through bounded local-dictionary and analysis-model stages running in parallel.
- Render local dictionary content immediately while the model context meaning cycles through an animated ellipsis. Preserve dictionary content when the model stage fails.
- Rebuild the word panel around Yomitan's display hierarchy and its installed `26.11.25.0` styles: a compact headword and reading, rounded part-of-speech and dictionary tags on one left-aligned row, numbered sense headings, readable body text, example indentation, and translation provenance.
- Put the analysis model's context-specific meaning immediately below the tag row. Keep it visible when no local dictionary entry matches.
- Preserve SGKK's sibling example spans as separate Japanese and Chinese lines, then style Japanese examples in green and their Chinese translations in blue with consistent indentation.
- Use the OALD bundle's bundled stylesheet cues for bold Chinese definitions, pattern colors, and quiet metadata while keeping Japanese-specific system fonts.
- Preserve supplementary-plane CJK characters while removing only the Yomitan audio and link icons that the result font cannot draw.
- Suppress duplicate Japanese headword-and-reading lines only when they match the dictionary's recorded reading, avoiding false removal of normal example text.
- Render the Yomitan-style word document consistently for the initial result, hover and selection lookups, and every font-size update.
- Replace the result-window header actions with standard settings, minimize, maximize or restore, and close controls, all aligned at the same size in the upper-right.
- Replace the minimized result strip with a draggable circular topmost Google Translate icon centered exactly on the window's minimize button, including in the upper corners where the circle may extend slightly beyond a screen edge. When the icon is dragged and expanded, the full window keeps its pre-minimize size and repositions so its own minimize button is again centered on the icon. Right-click exposes restore and close actions.
- Remember the result window's last manually resized width and height in DPI-independent units, then apply that size to later screenshots while still clamping oversized dimensions to the current virtual screen.
- Recover the `explanation` field from truncated or slightly malformed meaning JSON, and suppress JSON envelopes, field names, or code fences instead of displaying model source text in the meaning tab.
- Rework the meaning prompt around comprehensible input: non-English sources begin with a shorter, easier sentence in the source language, followed by two or three plain Chinese sentences covering the current meaning, tone, context, and one high-value expression.
- Keep the newest cached word selection visible when an older lookup is still pending, distinguish OCR-in-progress copy from translation-complete copy, and cancel or suppress lookups and reruns for result windows that close during startup.
- Preserve usable partial translations when a model reaches its token limit, report terminal rerun failures in the result window, and avoid caching transient lookup HTTP or transport errors.
- Restore a maximized result window under the pointer when its title bar is dragged, then continue normal movement.
- Verify the controls with the real WinForms smoke at normal and 160% font scales, including maximize-drag restore, minimize-from-maximized restore, exact minimize-button centering in the upper-left and upper-right layouts, circular-icon dragging, minimize-button anchoring after the icon is dragged to either upper corner, background updates in the DPI-scaled icon window, region-shape checks, resize-edge suppression, saved-size reuse in a later screenshot, footer geometry, and circular-window restoration.
- Verify the Yomitan-style word document with the real WinForms helper at normal and 160% font scales, including single-value meanings, Chinese labels, example bullets, same-row rounded dictionary tags, Japanese example and translation line pairs, hover and selection lookups, and responsive recomposition.
- Verify truncated and unescaped meaning JSON recovery against the actual leaked response shape, confirm JSON-only payloads never become explanation text, and test that the meaning prompt requires simplified source-language input plus concise Chinese scaffolding.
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
