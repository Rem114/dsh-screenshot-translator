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
Every successful runtime re-registration also emits a `hotkey` event. A startup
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
  "model": "vision-model",
  "markdown": "complete user-facing report",
  "structured": {
    "sourceLanguage": "en",
    "sourceType": "word | sentence | paragraph | mixed",
    "recognizedText": "source text",
    "translationZh": "Faithful, natural Chinese translation",
    "translationEn": "Simpler English rewrite; empty for Japanese and other non-English sources",
    "explanation": "One coherent Chinese paragraph covering meaning, context, tone, reference, usage, and likely misunderstandings",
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

The host prompt asks the model to segment every independently understandable word
or phrase in the recognized text, up to 60 entries. `word` keeps the source surface
form and `dictionaryForm` supplies the lemma or Japanese dictionary form. The host
uses that dictionary form to query imported Yomitan dictionaries before falling back
to the model meaning. No-space Japanese, Chinese, and Korean entries are accepted
without the English-only whitespace check.

An error result remains:

```json
{"ok":false,"error":"..."}
```

When structured content exists, the helper uses one unified result window. A
selectable original-text box stays pinned at the top. The lower area uses three
tabs that share one large content area: **译文**, **单词释义**, and **意思拆解**.
The word tab groups each word header, reading or IPA, part of speech, dictionary
source, numbered dictionary meanings, and a small model context supplement. The
meaning tab renders one coherent Chinese explanation. Japanese and other
non-English sources suppress `translationEn` and never show an English rewrite.
Only English sources may show the optional comprehensible-English paragraph. A
streamed partial result can show the translation first while the other tabs are
still being generated. Completed requests with no usable word or meaning content
show an explicit failure reason instead of remaining in a loading state. If no
meaningful structured content exists, the helper shows `structured.markdown`, then
root `markdown`, then root `text` in the translation tab. All source text is
escaped before plain-text or RTF rendering.

The top original-text control remains selectable. Hovering an English word uses
its character index to look up the matching structured entry, updates the word
tab, and switches to that tab automatically. Selecting a word or phrase takes
precedence and performs the same lookup. Matching is case-insensitive and
punctuation-normalized, with a small inflection fallback for older stored results.
A missed lookup keeps the selection and shows a clear `未找到匹配词条` notice.

The copy button uses the complete Markdown report when present and otherwise
builds a plain-text report from all structured sections. Escape closes the unified
window.

## Result-window layout and visual treatment

The unified result is one topmost WinForms window with one shared visual system.
It uses white and `#F8FAFC` surfaces, a one-pixel `#DCE5F0` outline, rounded
corners, a light system drop shadow, a small blue accent marker, and neutral icon
buttons. No third-party visual assets are used.

```text
[original text, pinned at top]
[译文] [单词释义] [意思拆解]
[active tab content]
[status]                   [复制全部]
```

The initial layout tries positions to the right, left, below, and above the
selection, scores them to avoid covering the selection, and clamps the window to
the virtual screen. The frameless window supports edge and corner resizing
through `WM_NCHITTEST`. Rich-text controls hide system scrollbars so the result
does not accumulate nested scroll tracks. Wheel, touchpad, and keyboard scrolling
continue to work. It remains one draggable window on both wide and narrow screens.
Dragging the title while maximized restores the window beneath the pointer and
continues the move. Minimizing swaps the same window to a draggable circular
topmost Google Translate icon at the original result-window position. Left-click
restores the result at the icon's current position and the right-click menu
provides restore and close actions. There are no separate word or meaning forms to
manage.

## Control files

- `helper-control.json` accepts `{"action":"exit"}` or
  `{"action":"hotkey","hotkey":"Ctrl+Alt+D"}`. The helper atomically renames and
  consumes the file before handling the command, so a subsequent launch does not
  replay it.
- An empty file named `helper-exit`, `exit.control`, or `exit` requests shutdown.
  Every matching sentinel present at that poll is deleted before the process exits.
- `helper-config.json` is the persistent hotkey and bubble setting used at startup.
  The helper does not delete user configuration or unrelated state files.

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
builds the result-window model menu and verifies that selecting another model
emits the expected `model-settings` protocol event.

Run the protocol, control-file, and restart test:

```powershell
powershell.exe -NoLogo -NoProfile -NonInteractive -ExecutionPolicy Bypass `
  -File .\test\screenshot-capture\smoke.ps1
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
  -File .\test\screenshot-capture\smoke.ps1 -ExerciseUi
```

Add `-WordPreviewPath <file.png>` to capture the active word tab, including the
Yomitan-style headword hierarchy, part-of-speech tags, a rounded center-aligned
dictionary-source pill on the same left-aligned row, numbered senses, examples,
and model context supplement, before the remaining interaction checks run.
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
- `structured.words` reaches the word tab with a Yomitan-style headword and
  reading pair, inline part-of-speech tags, a single rounded dictionary-source
  pill immediately after them, numbered senses, dictionary meanings, examples,
  and model context supplement;
- `structured.explanation` reaches the meaning tab as one coherent paragraph;
- an English result may show comprehensible English, while a Japanese result keeps
  the meaning tab Chinese-only even if `translationEn` is present in the JSON;
- a completed empty word request shows its failure reason instead of the
  “词义还在整理中…” loading copy;
- the original-text pane scrolls with the mouse wheel and its drag handle changes
  the pane height;
- long translation and word content remain reachable with hidden scrollbars;
- the upper-right minimize, maximize, and close controls render as one aligned
  caption group, while the settings gear sits at the lower-left edge;
- maximize changes to a restore control and returns to the original window size;
- dragging a maximized title bar restores the original size and moves the window;
- minimize replaces the full result with a 64-DIP topmost circular icon window,
  scaled with the monitor DPI at the result window's original position;
- dragging moves the circular icon without triggering its restore click, and a
  later click restores the full window at the icon's current position;
- the icon window is a tabbable push-button with an accessible `谷歌翻译图标`
  label and restores with either Enter or a physical left-click;
- minimizing from a maximized window restores it as maximized;
- a result-file update received while minimized leaves the icon compact and does
  not reactivate it;
- the minimized icon does not expose resize edges;
- the result settings panel opens above the lower-left gear without crossing the
  footer, and the gear does not overlap the status or model text;
- the result settings panel toggles hover and selection lookup independently,
  shows both modes can coexist, and emits persisted font-scale changes;
- the result layout remains usable at 130% and 160% font sizes and at the compact
  supported window size;
- selecting text in the top original control updates the word tab, including a
  clear unmatched-word notice and then a matched word entry;
- selecting the Japanese verb stem `渡さ` keeps a two-character range and matches
  the dictionary entry supplied in the structured lookup data;
- the result toolbar includes an enabled offline speech button when a word is
  available;
- the footer model selector is enabled when the result includes a vision-model
  catalog and displays the current model;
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
4. Hover several words in the top original text and drag-select a word and a phrase.
   Confirm the window automatically switches to **单词释义**, matched entries show
   their own details, and an unmatched selection displays the explicit not-found
   notice.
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
10. Open and close the lower-left settings gear. Confirm the interaction panel
    appears above it and remains fully inside the window at compact sizes.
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
