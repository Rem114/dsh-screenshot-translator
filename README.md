<p align="right">
  <kbd>English</kbd>
  ·
  <a href="README.zh.md"><kbd>简体中文</kbd></a>
</p>

# DSH Screenshot Translator

A standalone DeepSeekRuntime plugin for translating text from any Windows screen region. It uses the image-capable model already configured in DSH, keeps the recognized source text selectable, and presents translation, local dictionary meanings, and a natural-language explanation in one result window.

![Word lookup result](docs/word-lookup.png)

## Features

- Global hotkey screenshot capture with a custom hotkey recorder.
- One result window with pinned, selectable source text and three tabs: **译文**, **单词释义**, and **意思拆解**.
- Vision OCR and translation through the DSH model catalog. No separate API key is stored by this plugin. Settings let you choose an image-capable OCR model separately from the analysis model used for translation, context meanings, and explanations.
- Language-aware local lookup for Yomitan and Yomitan-format dictionaries.
- Word definitions use a Yomitan-style visual hierarchy for headwords, readings, part-of-speech and dictionary tags, numbered senses, definitions, examples, and translation provenance, with Japanese-aware system fonts. Dictionary sources use a dedicated rounded, center-aligned pill immediately after the left-aligned part-of-speech tag. Japanese examples and Chinese translations retain the source dictionary's two-line structure.
- Built-in ECDICT English-to-Chinese dictionary, imported into SQLite on first use.
- Japanese dictionary-form lookup and script-based language fallback.
- Japanese word-span hit testing that prefers complete inflections such as `使わず → 使う` and corrects double-click selection to the matched dictionary span.
- Initial captures produce translation and the meaning breakdown without preloading word definitions. Hovering or selecting a word starts local and model lookups in parallel. Dictionary results appear immediately while the context meaning shows an animated ellipsis, then the model meaning replaces the placeholder. Dictionary content remains visible if the model lookup fails.
- The meaning breakdown follows a comprehensible-input structure. Non-English source text begins with one shorter, easier sentence in the source language, followed by two or three plain Chinese sentences explaining the current meaning, tone, context, and one useful expression. Truncated or malformed model JSON is recovered by extracting only the explanation text, so field names and code wrappers are not shown.
- A speech button that uses an installed offline Windows voice and prefers the dictionary reading for the current word.
- Recent translations open in a compact right-side drawer with the list and full result scrolling inside it.
- Model changes in settings save immediately for the next capture.
- Separate OCR and analysis model buttons in the result footer. Switching OCR immediately runs OCR again on the current capture; switching analysis immediately regenerates its translation and meaning breakdown from the recognized text.
- Hover lookup and selection lookup controls that can work together.
- Result font scaling from 80% to 160%, with the settings gear and standard minimize, maximize or restore, and close controls aligned at matching sizes in the upper-right. Minimizing leaves a draggable circular Google Translate icon centered on the minimize button you just clicked, including in the upper corners. When a moved icon is clicked, the full window keeps its previous size and repositions so its own minimize button sits exactly on that icon center. Anchoring at the left edge can therefore place part of the window beyond the visible screen so the center match remains exact. Right-click exposes restore and close actions. Dragging a maximized window's title restores it under the pointer.
- The result window remembers the width and height from your last manual edge drag in DPI-independent units, then opens future screenshots at that size. Oversized dimensions are limited to the available virtual screen.
- Rounded iOS-style controls, resizable result window, hidden system scrollbars, and wheel or keyboard scrolling.
- Editable personal prompt rules while preserving the fixed JSON schema and screenshot prompt-injection guard.
- Recent translation history stored as text without retaining screenshots.

## Requirements

- DSH Desktop on Windows.
- Windows PowerShell 5.1, which is included with Windows.
- An image-capable model configured in DSH.
- Node.js 24 or newer for dictionary indexing and the Host plugin.

## Install from this repository

The package is a standard DSH bundle. Install it through **Settings → Plugins → Add plugin**, or install the package directory with the DSH plugin manager. Do not copy only `lib/client.js`. The bundle patch must also be installed.

After installation, open **Settings → 截图翻译** to choose the hotkey and model. The default shortcut is `Alt+Z`.

## Local dictionaries

The repository ships ECDICT at `data/dictionaries/ecdict.csv`. On first start the plugin creates a local SQLite index and enables ECDICT automatically. The ECDICT license is included in [LICENSES/ECDICT-MIT.txt](LICENSES/ECDICT-MIT.txt).

Additional Yomitan ZIP files and ECDICT CSV or SQLite files can be imported from the settings page. Imported source files and the unified index remain inside this plugin's `data/dictionaries` directory, so backing up the plugin directory also backs up the dictionaries.

The proprietary Shogakukan Japanese-Chinese dictionary used during development is not distributed. Users may import such a dictionary only when they have permission from its publisher.

## Data and privacy

Runtime settings and recent text results are stored in:

```text
%USERPROFILE%\.dsh\screenshot-translator
```

Selected screenshots are temporarily stored in that directory and removed after analysis. Image content is sent only through DSH's configured attachment and LLM services to the model selected in this plugin. Dictionary lookup stays local.

## Development

```powershell
node --test test/screenshot-translator/host.test.mjs test/screenshot-translator/dictionary.test.mjs
node test/client-verify.mjs
powershell.exe -NoProfile -ExecutionPolicy Bypass `
  -File .\test\screenshot-capture\lookup.ps1
powershell.exe -NoProfile -ExecutionPolicy Bypass `
  -File .\test\screenshot-capture\smoke.ps1 -ExerciseUi
```

The native smoke test uses the real WinForms result window, a synthetic screen selection, 130% and 160% font layouts, long-content scrolling, the compact window size, and helper restart behavior.

## Marketplace availability

Publishing this repository does not automatically add it to the default DSH plugin market. The community market reads its curated catalog from `awesome-dsh-plugin`, so inclusion there requires a pull request to that registry.

The repository also provides a format-1 custom Discover index:

```text
https://raw.githubusercontent.com/Rem114/dsh-screenshot-translator/main/market-index.json
```

Add that URL under **Plugins → Discover → Index sources** to browse and install the plugin from this repository.

## License

Plugin source is available under the [MIT License](LICENSE). Third-party material and exclusions are documented in [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md).
