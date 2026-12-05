# Windows screenshot helper test notes

`lib/screenshot-capture.ps1` is a Windows PowerShell 5.1 WinForms helper for DSH.
It owns a global hotkey, captures the physical virtual desktop before its overlay
appears, saves a selected PNG, emits line-delimited JSON on stdout, and optionally
shows a translation card beside the selection. It has no external runtime
dependencies.

## Runtime contract

Launch it with Windows PowerShell 5.1 and keep the process alive:

```powershell
powershell.exe -NoLogo -NoProfile -NonInteractive -STA `
  -ExecutionPolicy Bypass `
  -File ".\lib\screenshot-capture.ps1" `
  -StateDir "$env:TEMP\dsh-screenshot-translator-state"
```

The default and fallback hotkey is `Ctrl+Alt+D`. `helper-config.json` overrides it:

```json
{
  "hotkey": "Ctrl+Alt+D",
  "showBubble": true,
  "hoverLookup": true,
  "selectionLookup": true,
  "fontScale": 110
}
```

The helper polls the config and re-registers a changed `hotkey` without restarting.
It also applies lookup-mode and font-scale changes to open result windows. The
result-window gear emits `{"type":"lookup-settings",...}` so the host can persist
changes back into `settings.json` and `helper-config.json`.

The footer has separate OCR and analysis model selectors. Either selector emits
the complete pair below so the host can persist both settings and immediately
rerun the affected capture:

```json
{"type":"model-settings","id":"capture-id","ocrProvider":"provider-a","ocrModel":"vision-a","analysisProvider":"provider-b","analysisModel":"text-b"}
```

Every successful hotkey re-registration also emits a `hotkey` event. A startup
fallback is reported by `ready.hotkey`. Diagnostics are written only to
`helper.log`; stdout contains only these event objects, one per line:

```json
{"type":"ready","hotkey":"Ctrl+Alt+D"}
{"type":"hotkey","hotkey":"Ctrl+Alt+Shift+F11"}
{"type":"capture","id":"20261130-160000-000-abcd1234","path":"C:\\state\\capture-20261130-160000-000-abcd1234.png","width":420,"height":260}
{"type":"exit"}
```

A cancelled selection emits no `capture` event.

## Host requests and structured results

For `POST /capture`, the host can atomically create:

```text
<StateDir>\capture-request.json
{"id":"stable-unique-request-id"}
```

The helper consumes the request file, opens the selection overlay, and uses the
requested id in the `capture` event. The host can then atomically write:

```text
<StateDir>\result-<id>.json
```

A structured success result has this shape:

```json
{
  "ok": true,
  "provider": "analysis-provider",
  "model": "analysis-model",
  "ocrProvider": "ocr-provider",
  "ocrModel": "vision-model",
  "analysisProvider": "analysis-provider",
  "analysisModel": "analysis-model",
  "revision": 2,
  "lookupUrl": "http://127.0.0.1:PORT/dsh-screenshot-translator/word-lookup",
  "wordLookup": {
    "state": "deferred",
    "url": "http://127.0.0.1:PORT/dsh-screenshot-translator/word-lookup"
  },
  "availableOcrModels": [],
  "availableAnalysisModels": [],
  "markdown": "complete user-facing report",
  "structured": {
    "sourceLanguage": "en",
    "sourceType": "word | sentence | paragraph | mixed",
    "recognizedText": "source text",
    "lookupUrl": "http://127.0.0.1:PORT/dsh-screenshot-translator/word-lookup",
    "wordLookup": {"state": "deferred", "url": "http://127.0.0.1:PORT/dsh-screenshot-translator/word-lookup"},
    "translationZh": "Faithful, natural Chinese translation",
    "translationEn": "Simpler English rewrite; empty for Japanese and other non-English sources",
    "explanation": "For non-English sources, one simpler source-language sentence followed by two or three plain Chinese sentences about meaning, tone, context, and one useful expression",
    "words": [
      {
        "word": "jumps",
        "dictionaryForm": "jump",
        "phonetic": "dʒʌmps",
        "partOfSpeech": "verb",
        "meaningsZh": ["跳；跃"],
        "modelMeaningsZh": ["此处表示越过"],
        "definitionEn": "springs into the air or over an obstacle",
        "dictionarySource": "Imported dictionary title and attribution"
      }
    ],
    "grammar": [],
    "collocations": [],
    "pitfalls": [],
    "markdown": "complete user-facing report"
  }
}
```

The analysis result keeps word definitions lazy. The word tab initially shows one
short prompt and never renders the structured `words` array as a preloaded list.
Hovering or selecting text starts two requests concurrently against the host URL
from `lookupUrl`, `wordLookup.url`, or `structured.wordLookup.url`. The
dictionary-only request adds `dictionaryOnly:true`:

```json
{"text":"quick","sourceLanguage":"en","dictionaryOnly":true}
```

The dictionary-only body intentionally omits `context`, `provider`, and `model` so
local lookup does not depend on analysis-model configuration. The normal model
request carries the full context and model pair without `dictionaryOnly`. The accepted
success response contains either a singular `word` object, a `words` array, or both:

```json
{"ok":true,"state":"resolved","word":{...},"words":[{...}],"sourceLanguage":"en","provider":"analysis-provider","model":"analysis-model"}
```

A dictionary hit renders immediately. While the model leg is pending, the context
meaning area cycles through one to three dots using the existing lookup timer. A
dictionary miss keeps the selected headword with the same loading placeholder. When
the model succeeds, the combined word replaces the provisional state. If the model
fails after a dictionary hit, the dictionary content remains visible with a clear
context-loading error. Successful final and dictionary-miss responses retain the
existing cache and stale-generation rules. If the host omits a lookup URL, older
results still resolve from preloaded `structured.words` or
`structured.lookupWords`.

The model's contextual meaning always appears immediately below the native tag
row. This remains true for a model-only word with no dictionary source or local
dictionary hit. Part-of-speech and dictionary-source labels are native rounded,
center-aligned pills on one left-aligned row. Compact headword and phonetic text
sit above them, followed by the context meaning and any numbered dictionary senses.

An error result remains:

```json
{"ok":false,"error":"..."}
```

When structured content exists, the helper uses one unified result window. A
selectable original-text box stays pinned at the top. The lower area uses three
tabs that share one large content area: **译文**, **单词释义**, and **意思拆解**.
The meaning tab renders one coherent explanation following comprehensible-input
priorities. Japanese and other non-English sources suppress `translationEn`, begin
with a shorter and easier sentence in the source language, then use two or three
plain Chinese sentences for the current meaning, tone, context, and one useful
expression. Only English sources may show the optional comprehensible-English
paragraph. Truncated meaning JSON is recovered by extracting the `explanation`
field, and a JSON-only payload without recoverable prose is never rendered as
visible source code. A streamed partial result can show the translation first
while the other tabs are still being generated. If no meaningful structured
content exists, the helper shows `structured.markdown`, then root `markdown`, then
root `text` in the translation tab. All source text is escaped before plain-text
or RTF rendering.

The copy button uses the complete Markdown report when present and otherwise
builds a plain-text report from all structured sections. Escape closes the unified
window.

## Result-window layout and visual treatment

The unified result is one topmost WinForms window with one shared visual system.
It uses white and `#F8FAFC` surfaces, a one-pixel `#DCE5F0` outline, rounded
corners, a light system drop shadow, a small blue accent marker, and neutral icon
buttons. No third-party visual assets are used.

```text
[title]                                [gear][minimize][maximize][close]
[original text, pinned at top]
[译文] [单词释义] [意思拆解]
[active tab content]
[status]                                     [复制全部]
[OCR model selector] [analysis model selector]
```

The settings gear and minimize control share one 46-by-44 caption-button geometry.
The gear sits immediately left of minimize. Its interaction panel opens below the
gear at the top-right. The footer exposes separate OCR and analysis quick-switch
selectors, both sourced from `availableOcrModels` and `availableAnalysisModels`
(with `ocrModels`, `analysisModels`, or legacy `availableModels` accepted for
older hosts).

The initial layout tries positions to the right, left, below, and above the
selection, scores them to avoid covering the selection, and clamps the window to
the virtual screen. It first applies the size from the last completed manual
window-edge drag, stored as DPI-independent `widthDip` and `heightDip` values in
`result-window-state.json`; dimensions that no longer fit the current virtual
screen are reduced before placement. The frameless window supports edge and
corner resizing through `WM_NCHITTEST`. Rich-text controls hide system scrollbars
so the result does not accumulate nested scroll tracks. Wheel, touchpad, and
keyboard scrolling continue to work. It remains one draggable window on both wide
and narrow screens. Dragging the title while maximized restores the window beneath
the pointer and continues the move. Minimizing swaps the same window to a
draggable circular topmost Google Translate icon centered exactly on the minimize
button, including upper-corner layouts where the circle can overhang the screen
edge. Moving the icon changes the restore anchor but not the pre-minimize window
size. A left-click restores the full window with its minimize-button center on the
icon center, or restores it maximized when it was maximized. A window anchored near
the upper-left can extend beyond the left screen edge so the button-center match
stays exact. The right-click menu provides restore and close actions.

## Control files

- `helper-control.json` accepts `{"action":"exit"}` or
  `{"action":"hotkey","hotkey":"Ctrl+Alt+D"}`. The helper atomically renames and
  consumes the file before handling the command, so a subsequent launch does not
  replay it.
- An empty file named `helper-exit`, `exit.control`, or `exit` requests shutdown.
  Every matching sentinel present at that poll is deleted before the process exits.
- `helper-config.json` is the persistent hotkey and bubble setting used at startup.
  The helper does not delete user configuration or unrelated state files.
- `result-window-state.json` stores the last user-completed result-window size as
  `widthDip` and `heightDip`. Internal splitter drags and programmatic layout
  changes do not replace it.

## Automatic smoke test

Run the lookup resolver regression test from Windows PowerShell 5.1:

```powershell
powershell.exe -NoLogo -NoProfile -NonInteractive -ExecutionPolicy Bypass `
  -File .\test\screenshot-capture\lookup.ps1
```

It loads the resolver functions from the helper and verifies that a Japanese
character inside `使っている` resolves to one text element, a dictionary-backed
negative form `使わず` takes priority over its shorter fallback segments, the
verb stem `渡さ` wins over the kana suffix `さ`, an unsegmented Japanese fallback
stays on one text element, and English word fallback remains unchanged. It also
builds both result-window model menus and verifies that selecting either role
emits one `model-settings` event containing the capture id and both complete
provider/model pairs. It also verifies that selecting the already active pair is a
status-preserving no-op, model changes cancel in-flight lookup generation, and a
stale completed lookup is discarded without entering the cache.

Run the protocol, control-file, and restart test with a bounded timeout:

```powershell
powershell.exe -NoLogo -NoProfile -NonInteractive -ExecutionPolicy Bypass `
  -File .\test\screenshot-capture\smoke.ps1 -TimeoutSeconds 60
```

It parses the helper with the Windows PowerShell 5.1 parser, launches the real
helper, and verifies:

- `ready` and runtime `hotkey` events;
- persistent config hotkey re-registration;
- one-time `helper-control.json` hotkey consumption;
- deletion of all three exit sentinel names;
- one-time `helper-control.json` exit consumption;
- two subsequent launches with no stale exit command or sentinel;
- preservation of `helper-config.json`, `settings.json`, a marker user-state file,
  and empty stderr during clean shutdown.

To also exercise the real overlay and structured card UI:

```powershell
powershell.exe -NoLogo -NoProfile -NonInteractive -ExecutionPolicy Bypass `
  -File .\test\screenshot-capture\smoke.ps1 -ExerciseUi -TimeoutSeconds 60
```

`smoke.ps1` starts `lookup-server.ps1` on loopback for the UI run. The fixture
records each POST body and returns dictionary-backed, model-only, successful miss,
HTTP 503 JSON-error, and dropped-connection cases.

Add `-WordPreviewPath <file.png>` to capture the initial lazily loaded word tab.
The later selected-word checks capture the Yomitan-style headword hierarchy,
center-aligned native part-of-speech and dictionary-source pills on one left row,
the model context meaning immediately below them, numbered senses, and examples.
`-JapaneseWordPreviewPath <file.png>` captures the Japanese lookup used to verify
separate example and translation lines.
`-ResultFontScale 160` runs the same UI checks at the maximum supported size.
`-MinimizedPreviewPath <file.png>` captures the circular minimized icon window.
`-SmallWindowPreviewPath <file.png>` also exercises the compact window size.

`-ExerciseUi` briefly covers the desktop. It sends a synthetic drag to the real
overlay, validates the PNG and capture event, writes a structured word-and-sentence
result, and verifies through the actual child-window text that:

- only one top-level result window is created;
- `recognizedText` appears in the pinned original area at the top;
- `translationZh` and the three tab labels appear in the same window;
- the initial word tab shows only its lightweight prompt and preloads no definition;
- hover and selection launch the normal model request and a parallel
  `dictionaryOnly:true` request;
- a delayed model response proves dictionary content renders first while the
  context placeholder cycles through different ellipsis lengths;
- a model failure after a dictionary hit leaves the dictionary content visible with
  a context-load error;
- the returned model context meaning appears above dictionary senses and remains
  visible for a model-only response with no local dictionary source;
- part-of-speech and dictionary-source labels render as native rounded pills on one
  left-aligned row;
- repeated lookup of the same word uses cache without another POST;
- a cached model-only result retries dictionary enrichment when the earlier local
  lookup failed;
- successful miss responses are cached, while HTTP and transport failures show
  their server/client message and remain retryable;
- a model-only meaning is rendered once even when older responses also repeat it
  in `meaningsZh`;
- changing either model or receiving a new result revision cancels the current
  lookup generation and ignores stale responses;
- selecting the already active model leaves the status unchanged;
- legacy preloaded `lookupWords` still resolves when a result has no lookup URL;
- `rerunError` and terminal `phase` values replace partial loading copy with a
  visible failed, timed-out, or cancelled status;
- closing the result emits `result-window-closed` with the capture id;
- `structured.explanation` reaches the meaning tab as one coherent paragraph,
  without JSON wrappers or model field names;
- an English result may show comprehensible English, while a Japanese result keeps
  the meaning tab Chinese-only even if `translationEn` is present in the JSON;
- a completed result with deferred lookup leaves the lightweight prompt instead of
  a “词义还在整理中…” loading state;
- the original-text pane scrolls with the mouse wheel and its drag handle changes
  the pane height;
- long translation and word content remain reachable with hidden scrollbars;
- the settings gear, minimize, maximize, and close controls share one aligned
  46-by-44 caption geometry, with the gear immediately left of minimize;
- maximize changes to a restore control and returns to the original window size;
- dragging a maximized title bar restores the original size and moves the window;
- minimize replaces the full result with a 64-DIP topmost circular icon window,
  scaled with the DPI of the monitor containing the clicked minimize button;
- the circular icon's center remains exactly on the minimize-button center when
  the full result is tested in both upper-left and upper-right layouts, allowing
  only the circle edge to overhang the screen;
- moving the circular icon does not trigger its restore action, and a later
  synthesized button click keeps the pre-minimize size while repositioning the
  window so its minimize-button center matches the moved icon center;
- the same button-center assertion is repeated after moving the icon to the
  upper-left and upper-right screen corners;
- a completed manual window resize writes DPI-independent dimensions to
  `result-window-state.json`, and a second screenshot opens at that saved size;
- the icon window is a tabbable push-button with an accessible `谷歌翻译图标`
  label and restores with either Enter or a synthesized button click;
- minimizing from a maximized window restores it as maximized;
- a result-file update received while minimized leaves the icon compact and does
  not reactivate it;
- the minimized icon does not expose resize edges;
- the result settings panel opens below the top-right gear and stays inside the
  result window;
- the result settings panel toggles hover and selection lookup independently,
  shows both modes can coexist, and emits persisted font-scale changes;
- the smoke parks the pointer and drains hover intent before asserting that the
  lazy word tab is initially empty;
- the smoke allocates unused function hotkeys dynamically, avoids stale pointer
  input around physical actions, and checks that both restart `ready` events keep
  the updated hotkey;
- the result layout remains usable at 130% and 160% font sizes and at the compact
  supported window size;
- selecting text in the top original control updates the word tab, including a
  clear unmatched-word notice and then a matched word entry;
- selecting the Japanese verb stem `渡さ` keeps a two-character range and matches
  the dictionary entry supplied in the structured lookup data;
- the result toolbar enables offline speech only after a word is selected;
- separate footer OCR and analysis selectors are enabled from their catalogs and
  display the current provider/model pairs;
- switching tabs keeps the pinned original and does not open additional windows;
- the unified window fits inside the virtual screen on wide and narrow inputs;
- the layout function always returns one `single` rectangle;
- Escape and the main close button close the unified window.

The smoke does not judge colors, typography, final visual polish, clipboard
contents, or drag feel through synthetic input. Those remain manual checks.

## Manual acceptance checklist

1. Start with `showBubble: true` and use an available hotkey. Select a small region
   and confirm one unified result window appears beside it when space permits.
2. Repeat near each screen edge and across a mixed-DPI multi-monitor layout. Confirm
   the selected pixels in the PNG are undimmed and the window stays inside the
   virtual screen.
3. With a structured result, confirm the original text is pinned at the top and the
   translation, word meanings, and meaning breakdown all open in the same window.
4. Confirm the word tab starts with only its lookup prompt. Hover and select several
   words. Verify the asynchronous response appears, the model context meaning sits
   directly below the native tag row, repeated words come from cache, and a miss is
   a quiet one-line recovery message.
5. With a markdown-only or text-only result, confirm the full fallback text appears
   in **译文** and no stale word or meaning tabs remain.
6. Drag the unified window. Confirm it stays on the virtual screen and that no
   secondary window follows or jumps.
7. Switch among **译文**, **单词释义**, and **意思拆解** several times. Confirm the
   pinned original text remains available and scroll positions do not break.
8. Use the upper-right controls to minimize, maximize, restore, and close the
   unified window. Confirm minimize leaves a circular Google Translate icon at the
   result window's original upper-left position without taking keyboard focus from
   the previous application. Drag the icon to another spot and confirm releasing
   it does not restore the window. Confirm left-click restores it at that new
   position and the right-click menu can restore or close it. Dragging a maximized
   title bar restores it under the pointer, and Escape still closes the full
   window. Repeat minimization from the taskbar while maximized.
9. Create result windows on two monitors, minimize both, and confirm each circle
   appears on its original monitor and can be dragged independently.
10. Open and close the top-right settings gear. Confirm it has the same size and
    baseline as minimize, sits immediately left of it, and opens its panel below
    without crossing the footer at compact sizes.
11. Confirm **复制全部** copies the complete Markdown report, or the complete
    structured plain-text report when structured Markdown is absent. Paste into a
    plain-text editor and compare all source, translation, word, meaning,
    collocation, and understanding-reminder sections.
12. Write `helper-control.json {"action":"exit"}`, wait for shutdown, and restart.
    Confirm the new helper emits `ready` and stays running. Repeat with each sentinel
    name.
13. Test loading, empty-result, and error-result states. Confirm status and model
    text remain readable and the copy control never copies stale content.

## Verification limits

The automatic UI smoke is intended for a 150% scaling `2560x1600` virtual screen.
It exercises real WinForms windows and reads their child-window text, but it does
not provide a pixel-level visual approval or simulate reliable mixed-DPI dragging.
A genuinely mixed-DPI negative-coordinate desktop, final card aesthetics, drag
feel, copy behavior, and main-card Escape still require manual acceptance on the
target machine.
