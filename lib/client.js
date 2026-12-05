/**
 * dsh-screenshot-translator client half.
 *
 * This module owns only the screenshot-translation settings section and its
 * navigation icon. Host state is read through the same-origin API mounted by
 * the Host half at /dsh-screenshot-translator.
 */

window.__ModuleLoader__.load({
  id: "dsh-screenshot-translator",
  factory(require) {
    const react = require("react");
    const API_BASE = "/dsh-screenshot-translator";
    const LOCALE_NS = "screenshotTranslator";

    const DICT = {
      zh: {
        shotsNav: "截图翻译",
        shotsTitle: "截图翻译",
        shotsSubtitle:
          "按下快捷键框选屏幕上的单词、句子或段落，DSH 会用你选择的模型给出翻译、单词释义和可理解的意思拆解。",
        shotsLoading: "读取中…",
        shotsStatus: "状态",
        shotsReady: "全局快捷键已就绪",
        shotsStopped: "截图助手未运行",
        shotsHelperError: "截图助手异常",
        shotsBusy: "正在识别上一张截图…",
        shotsLastFailed: "最近一次识别失败：{x}",
        shotsHotkey: "全局快捷键",
        shotsHotkeyListening: "请直接按下新的组合键…",
        shotsHotkeyPreset: "选择常用组合",
        shotsHotkeyApply: "应用快捷键",
        shotsHotkeyApplying: "正在应用…",
        shotsHotkeyApplied: "快捷键已切换为 {hotkey}",
        shotsHotkeyHint:
          "点击上方快捷键框后直接按组合键。支持字母、数字、标点、方向键、小键盘和 F1–F24；录制完成后自动应用。",
        shotsHotkeyEmpty:
          "没有识别到有效组合键，请至少包含 Ctrl / Alt / Shift / Win 中的一个，再按一个可识别按键。",
        shotsModel: "模型设置",
        shotsModelOcr: "截图文字识别（OCR）模型",
        shotsModelOcrHint:
          "负责读取截图中的文字，只列出声明支持识图的模型。选择后立即保存，并用于下一次截图。",
        shotsModelAnalysis: "翻译与讲解模型",
        shotsModelAnalysisHint:
          "负责翻译、词汇解释和意思拆解，可独立选择纯文本模型，不必支持识图。选择后立即保存。",
        shotsModelCurrent: "当前：{model}",
        shotsModelVision: "支持识图",
        shotsModelUnknown: "能力未声明",
        shotsModelTextOnly: "纯文本",
        shotsModelLoading: "正在读取 DSH 模型列表…",
        shotsModelEmpty: "DSH 当前没有可选择的内置模型。",
        shotsModelOcrEmpty: "没有找到声明支持识图的可选模型。",
        shotsModelAnalysisEmpty: "没有可供翻译与讲解使用的模型。",
        shotsModelAvailable: "{count} 个可选",
        shotsModelOcrAvailable: "{count} 个支持识图",
        shotsModelApplyingOcr: "正在切换 OCR 模型…",
        shotsModelApplyingAnalysis: "正在切换讲解模型…",
        shotsModelAppliedOcr: "已切换文字识别模型：{model}",
        shotsModelAppliedAnalysis: "已切换翻译与讲解模型：{model}",
        shotsModelApplyFailed: "切换模型失败：{x}",
        shotsDictionaryTitle: "本地词典",
        shotsDictionaryHint:
          "可导入 Yomitan / Yomichan ZIP，以及 ECDICT 的 CSV 或 SQLite。命中本地词库时优先显示词典释义，未收录的词再由模型补充；原始词库和索引统一保存在插件的 data/dictionaries 目录。",
        shotsDictionaryImport: "导入词典文件",
        shotsDictionaryOpenFolder: "打开词典目录",
        shotsDictionaryOpeningFolder: "正在打开…",
        shotsDictionaryFolderOpened: "已在文件资源管理器中打开词典目录",
        shotsDictionaryFolderFailed: "打开词典目录失败：{x}",
        shotsDictionaryImporting: "正在导入 {name}…",
        shotsDictionaryImported: "已导入 {name}",
        shotsDictionaryAll: "全部词典",
        shotsDictionaryActive: "已启用",
        shotsDictionaryInactive: "已停用",
        shotsDictionaryEmpty: "还没有导入词典。",
        shotsDictionaryReady: "{enabled} / {total} 本已启用",
        shotsDictionaryTerms: "{count} 条",
        shotsDictionaryEnable: "启用",
        shotsDictionaryDisable: "停用",
        shotsDictionaryDelete: "删除",
        shotsDictionaryDeleteConfirm:
          "确定删除词典“{name}”吗？这会同时移除本机索引和插件目录中保存的原始词库文件。",
        shotsDictionaryDeleted: "词典已删除",
        shotsDictionaryLoadFailed: "读取本地词典失败：{x}",
        shotsDictionaryImportFailed: "导入词典失败：{x}",
        shotsDictionaryToggleFailed: "启停词典失败：{x}",
        shotsDictionaryDeleteFailed: "删除词典失败：{x}",
        shotsDictionaryTooLarge: "文件超过 {mb} MB",
        shotsDictionaryLanguage_other: "其他语言",
        shotsDictionaryLanguage_ja: "日语",
        shotsDictionaryLanguage_en: "英语",
        shotsDictionaryLanguage_zh: "中文",
        shotsDictionaryLanguage_ko: "韩语",
        shotsDictionaryLanguage_unknown: "多语言",
        shotsDictionaryLanguage_mixed: "双语/多语",
        shotsDictionaryKind_yomitan: "Yomitan",
        shotsDictionaryKind_ecdict_csv: "ECDICT CSV",
        shotsDictionaryKind_ecdict_sqlite: "ECDICT SQLite",
        shotsPromptTitle: "提示词与回复风格",
        shotsPromptHint:
          "下面是附加的个人规则，会追加在内置基础提示词之后。可规定讲解详略、语言风格、术语偏好和英语原文的简化难度；JSON 结构、字段和截图防注入规则保持不变。模型上下文很大，但单次回复仍有输出上限，插件会把翻译、词表和意思拆解拆成独立请求。",
        shotsPromptDefaultTitle: "内置基础提示词（只读）",
        shotsPromptDefaultMissing: "默认提示词暂未加载",
        shotsPromptLoaded: "内置默认已加载",
        shotsPromptCustomTitle: "附加个人规则",
        shotsPromptCounter: "{count} / 6000",
        shotsPromptPlaceholder:
          "例如：先用一句通俗中文概括，再解释语气和言外之意；专业术语保留英文并紧跟中文解释；英文改写控制在 B1 难度。",
        shotsPromptSave: "保存回复风格",
        shotsPromptSaving: "正在保存风格…",
        shotsPromptSaved: "回复风格已保存",
        shotsPromptReset: "恢复默认",
        shotsInteractionTitle: "阅读交互",
        shotsShowBubble: "在选区旁显示结果气泡",
        shotsShowBubbleHint: "关闭后仍可在“最近翻译”里查看结果。",
        shotsHoverLookup: "悬停查词",
        shotsHoverLookupHint: "鼠标停在顶部原文的词语上时自动查询。",
        shotsSelectionLookup: "划词查词",
        shotsSelectionLookupHint: "用鼠标选中词语或短语时查询。可与悬停查词同时开启。",
        shotsFontSize: "结果字号",
        shotsFontSizeHint: "调整原文、译文、单词释义、意思拆解和标签文字的大小。",
        shotsFontSizeValue: "{scale}%",
        shotsFontSizePreview: "清晰舒适地阅读原文和解释。",
        shotsSave: "保存设置",
        shotsSaved: "设置已保存并生效",
        shotsSaving: "正在保存…",
        shotsCapture: "试一次截图",
        shotsCaptureStarting: "正在打开选区…",
        shotsCaptureStarted: "选区已打开，拖到要翻译的区域后松开鼠标。",
        shotsRecent: "最近翻译",
        shotsRecentOpen: "打开最近翻译",
        shotsRecentDrawerTitle: "最近翻译",
        shotsRecentClose: "关闭最近翻译",
        shotsRecentHint: "列表和完整结果在右侧面板中打开，不再占用设置页高度。",
        shotsRecentEmpty: "还没有翻译记录。按快捷键截取第一张图片。",
        shotsOpenResult: "查看结果",
        shotsCloseResult: "收起结果",
        shotsLoadFailed: "读取截图翻译设置失败：{x}",
        shotsSaveFailed: "保存失败：{x}",
        shotsCaptureFailed: "无法打开截图选区：{x}",
        shotsResultFailed: "这次识别没有完成：{x}",
        shotsFailedShort: "失败",
        shotsBubbleOn: "结果气泡",
        shotsBubbleOff: "仅面板",
        shotsUnavailable: "不可用",
        shotsRetry: "重试",
      },
      en: {
        shotsNav: "Screenshot translation",
        shotsTitle: "Screenshot translation",
        shotsSubtitle:
          "Select a word, sentence, or paragraph anywhere on screen with a global shortcut. DSH sends the crop to your chosen model and returns a translation, definitions, and a plain-language meaning breakdown.",
        shotsLoading: "Loading…",
        shotsStatus: "Status",
        shotsReady: "Global shortcut is ready",
        shotsStopped: "Capture helper is not running",
        shotsHelperError: "Capture helper error",
        shotsBusy: "The previous screenshot is still being analyzed…",
        shotsLastFailed: "The last capture failed: {x}",
        shotsHotkey: "Global shortcut",
        shotsHotkeyListening: "Press the new shortcut now…",
        shotsHotkeyPreset: "Choose a common shortcut",
        shotsHotkeyApply: "Apply shortcut",
        shotsHotkeyApplying: "Applying…",
        shotsHotkeyApplied: "Shortcut changed to {hotkey}",
        shotsHotkeyHint:
          "Click the shortcut field and press a combination using letters, numbers, punctuation, arrow keys, the numeric keypad, or F1–F24. The shortcut applies immediately after recording.",
        shotsHotkeyEmpty:
          "No valid shortcut detected. Include Ctrl, Alt, Shift, or Win, then press a recognized key.",
        shotsModel: "Models",
        shotsModelOcr: "Screenshot text recognition (OCR) model",
        shotsModelOcrHint:
          "Reads text from the screenshot. Only models marked as supporting image input appear here. Changes are saved immediately for the next capture.",
        shotsModelAnalysis: "Translation and explanation model",
        shotsModelAnalysisHint:
          "Handles translation, definitions, and meaning analysis. Choose any suitable text model independently, including text-only models. Changes are saved immediately.",
        shotsModelCurrent: "Current: {model}",
        shotsModelVision: "Vision",
        shotsModelUnknown: "Capability unknown",
        shotsModelTextOnly: "Text only",
        shotsModelLoading: "Loading DSH models…",
        shotsModelEmpty: "No built-in DSH models are currently available.",
        shotsModelOcrEmpty: "No selectable model declares image support.",
        shotsModelAnalysisEmpty: "No model is available for translation and explanation.",
        shotsModelAvailable: "{count} available",
        shotsModelOcrAvailable: "{count} image-capable",
        shotsModelApplyingOcr: "Switching OCR model…",
        shotsModelApplyingAnalysis: "Switching explanation model…",
        shotsModelAppliedOcr: "OCR model changed to {model}",
        shotsModelAppliedAnalysis: "Translation and explanation model changed to {model}",
        shotsModelApplyFailed: "Could not switch model: {x}",
        shotsDictionaryTitle: "Offline dictionaries",
        shotsDictionaryHint:
          "Import Yomitan or Yomichan ZIP files, plus ECDICT CSV or SQLite. Dictionary entries are shown before model definitions, and the model fills gaps. Original files and the index are kept in the plugin's data/dictionaries directory.",
        shotsDictionaryImport: "Import dictionary file",
        shotsDictionaryOpenFolder: "Open dictionary folder",
        shotsDictionaryOpeningFolder: "Opening…",
        shotsDictionaryFolderOpened: "Opened the dictionary folder in File Explorer",
        shotsDictionaryFolderFailed: "Could not open the dictionary folder: {x}",
        shotsDictionaryImporting: "Importing {name}…",
        shotsDictionaryImported: "Imported {name}",
        shotsDictionaryAll: "All dictionaries",
        shotsDictionaryActive: "Enabled",
        shotsDictionaryInactive: "Disabled",
        shotsDictionaryEmpty: "No dictionaries imported yet.",
        shotsDictionaryReady: "{enabled} / {total} enabled",
        shotsDictionaryTerms: "{count} entries",
        shotsDictionaryEnable: "Enable",
        shotsDictionaryDisable: "Disable",
        shotsDictionaryDelete: "Delete",
        shotsDictionaryDeleteConfirm:
          "Delete “{name}”? This removes both the local index and the original dictionary file stored in the plugin directory.",
        shotsDictionaryDeleted: "Dictionary deleted",
        shotsDictionaryLoadFailed: "Could not load local dictionaries: {x}",
        shotsDictionaryImportFailed: "Could not import dictionary: {x}",
        shotsDictionaryToggleFailed: "Could not change dictionary status: {x}",
        shotsDictionaryDeleteFailed: "Could not delete dictionary: {x}",
        shotsDictionaryTooLarge: "File exceeds {mb} MB",
        shotsDictionaryLanguage_other: "Other language",
        shotsDictionaryLanguage_ja: "Japanese",
        shotsDictionaryLanguage_en: "English",
        shotsDictionaryLanguage_zh: "Chinese",
        shotsDictionaryLanguage_ko: "Korean",
        shotsDictionaryLanguage_unknown: "Multilingual",
        shotsDictionaryLanguage_mixed: "Bilingual/multilingual",
        shotsDictionaryKind_yomitan: "Yomitan",
        shotsDictionaryKind_ecdict_csv: "ECDICT CSV",
        shotsDictionaryKind_ecdict_sqlite: "ECDICT SQLite",
        shotsPromptTitle: "Prompt and response style",
        shotsPromptHint:
          "The editor below adds personal rules after the built-in base prompt. Adjust explanation depth, tone, terminology, and simplification difficulty for English source text. The JSON schema, field names, and screenshot-injection guard remain fixed. A large model context does not remove the per-response output limit, so translation, vocabulary, and meaning analysis use separate requests.",
        shotsPromptDefaultTitle: "Built-in base prompt (read-only)",
        shotsPromptDefaultMissing: "Default prompt is not loaded",
        shotsPromptLoaded: "Built-in default loaded",
        shotsPromptCustomTitle: "Additional personal rules",
        shotsPromptCounter: "{count} / 6000",
        shotsPromptPlaceholder:
          "Example: Start with one plain-language summary, then explain tone and implication. Keep technical terms in English with Chinese notes. Keep the simplified English around B1.",
        shotsPromptSave: "Save response style",
        shotsPromptSaving: "Saving style…",
        shotsPromptSaved: "Response style saved",
        shotsPromptReset: "Reset to default",
        shotsInteractionTitle: "Reading controls",
        shotsShowBubble: "Show results in a bubble beside the selection",
        shotsShowBubbleHint: "When off, results remain available under Recent translations.",
        shotsHoverLookup: "Hover lookup",
        shotsHoverLookupHint:
          "Look up a word automatically when the pointer rests over it in the pinned original text.",
        shotsSelectionLookup: "Selection lookup",
        shotsSelectionLookupHint:
          "Look up a word or phrase when you select it. This can run together with hover lookup.",
        shotsFontSize: "Result text size",
        shotsFontSizeHint:
          "Changes the size of the original text, translation, definitions, explanations, and tabs.",
        shotsFontSizeValue: "{scale}%",
        shotsFontSizePreview: "Read source text and explanations comfortably.",
        shotsSave: "Save settings",
        shotsSaved: "Settings saved and applied",
        shotsSaving: "Saving…",
        shotsCapture: "Try a capture",
        shotsCaptureStarting: "Opening selection…",
        shotsCaptureStarted: "Selection is open. Drag over the content to translate, then release.",
        shotsRecent: "Recent translations",
        shotsRecentOpen: "Open recent translations",
        shotsRecentDrawerTitle: "Recent translations",
        shotsRecentClose: "Close recent translations",
        shotsRecentHint: "The list and full result open in a right-side panel without taking space on this page.",
        shotsRecentEmpty: "No translations yet. Use the shortcut to capture the first image.",
        shotsOpenResult: "View result",
        shotsCloseResult: "Hide result",
        shotsLoadFailed: "Could not load screenshot translation settings: {x}",
        shotsSaveFailed: "Could not save: {x}",
        shotsCaptureFailed: "Could not open the capture overlay: {x}",
        shotsResultFailed: "This capture did not finish: {x}",
        shotsFailedShort: "Failed",
        shotsBubbleOn: "Result bubble",
        shotsBubbleOff: "Panel only",
        shotsUnavailable: "Unavailable",
        shotsRetry: "Retry",
      },
    };

    const CSS = `
      .dsh-sst-page { box-sizing: border-box; display: flex; flex-direction: column; gap: 14px;
        width: 100%; max-width: 760px; padding: 4px 2px 32px; color: var(--dsw-alias-label-primary);
        font-size: 13px; line-height: 1.5; }
      .dsh-sst-head { display: flex; flex-direction: column; gap: 4px; }
      .dsh-sst-title { margin: 0; font-size: 18px; line-height: 1.4; font-weight: 600; }
      .dsh-sst-subtitle, .dsh-sst-hint { margin: 0; color: var(--dsw-alias-label-tertiary);
        font-size: 12px; line-height: 1.65; }
      .dsh-sst-card { display: flex; flex-direction: column; gap: 10px; padding: 12px;
        border: .5px solid var(--dsw-alias-settings-card-stroke, var(--dsw-alias-border-l1));
        border-radius: var(--dsw-radius-xl, 12px);
        background: var(--dsw-alias-settings-card-fill, var(--dsw-alias-bg-layer-1)); }
      .dsh-sst-card-head { display: flex; align-items: center; justify-content: space-between; gap: 12px; }
      .dsh-sst-card-title { margin: 0; font-size: 13px; line-height: 20px; font-weight: 600; }
      .dsh-sst-status { display: inline-flex; align-items: center; gap: 6px; flex: none;
        color: var(--dsw-alias-label-secondary); font-size: 11px; }
      .dsh-sst-status::before { content: ""; width: 7px; height: 7px; border-radius: 999px;
        background: var(--dsw-alias-state-idle-primary); }
      .dsh-sst-status.ok { color: var(--dsw-alias-state-success-primary); }
      .dsh-sst-status.ok::before { background: var(--dsw-alias-state-success-primary); }
      .dsh-sst-status.warn { color: var(--dsw-alias-state-warn-primary); }
      .dsh-sst-status.warn::before { background: var(--dsw-alias-state-warn-primary); }
      .dsh-sst-status.err { color: var(--dsw-alias-state-error-primary); }
      .dsh-sst-status.err::before { background: var(--dsw-alias-state-error-primary); }
      .dsh-sst-key { box-sizing: border-box; display: flex; align-items: center; justify-content: center;
        width: 100%; min-height: 42px; padding: 8px 12px; border-radius: 12px;
        border: 1px solid var(--dsw-alias-border-l2); background: var(--dsw-alias-bg-layer-2, transparent);
        color: var(--dsw-alias-label-primary); font: inherit; font-size: 15px; font-weight: 600;
        letter-spacing: .02em; cursor: text; }
      .dsh-sst-key:hover { background: var(--dsw-alias-interactive-bg-hover, var(--dsw-alias-bg-layer-2)); }
      .dsh-sst-key-listening { color: var(--dsw-alias-brand-primary); }
      .dsh-sst-select, .dsh-sst-prompt { box-sizing: border-box; width: 100%; padding: 7px 10px;
        border-radius: 10px; border: 1px solid var(--dsw-alias-border-l2);
        background: var(--dsw-alias-bg-layer-1, transparent); color: var(--dsw-alias-label-primary);
        font: inherit; }
      .dsh-sst-select { min-height: 36px; }
      .dsh-sst-model-field { display: flex; flex-direction: column; gap: 6px; padding-top: 4px;
        border-top: .5px solid var(--dsw-alias-border-l2); }
      .dsh-sst-model-field:first-of-type { padding-top: 0; border-top: 0; }
      .dsh-sst-model-label { color: var(--dsw-alias-label-secondary); font-size: 12px;
        font-weight: 600; }
      .dsh-sst-model-current { color: var(--dsw-alias-label-tertiary); font-size: 11px;
        overflow-wrap: anywhere; }
      .dsh-sst-prompt { min-height: 120px; resize: vertical; line-height: 1.55; }
      .dsh-sst-prompt-label { display: flex; align-items: center; justify-content: space-between;
        gap: 12px; color: var(--dsw-alias-label-secondary); font-size: 12px; font-weight: 600; }
      .dsh-sst-prompt-hint { color: var(--dsw-alias-label-tertiary); font-size: 11px; }
      .dsh-sst-default-prompt { border: 1px solid var(--dsw-alias-border-l1); border-radius: 10px;
        background: var(--dsw-alias-bg-layer-2, transparent); overflow: hidden; }
      .dsh-sst-default-prompt > summary { cursor: pointer; padding: 8px 10px; font-size: 12px;
        font-weight: 600; color: var(--dsw-alias-label-secondary); }
      .dsh-sst-default-prompt > pre { box-sizing: border-box; max-height: 240px; overflow: auto;
        margin: 0; padding: 10px; border-top: 1px solid var(--dsw-alias-border-l1);
        white-space: pre-wrap; word-break: break-word; font: 11px/1.55 ui-monospace, monospace;
        color: var(--dsw-alias-label-secondary); }
      .dsh-sst-list { display: flex; flex-direction: column; gap: 0; margin: 0; padding: 0;
        list-style: none; border: .5px solid var(--dsw-alias-border-l2); border-radius: 12px; overflow: hidden; }
      .dsh-sst-row { display: grid; grid-template-columns: minmax(0, 1fr) auto; gap: 8px 12px;
        align-items: center; padding: 9px 11px; border-top: .5px solid var(--dsw-alias-border-l2); }
      .dsh-sst-row:first-child { border-top: 0; }
      .dsh-sst-row-copy { display: flex; flex-direction: column; gap: 2px; min-width: 0; }
      .dsh-sst-row-name, .dsh-sst-row-excerpt { overflow: hidden; text-overflow: ellipsis;
        white-space: nowrap; color: var(--dsw-alias-label-primary); font-size: 12px; font-weight: 600; }
      .dsh-sst-row-excerpt { font-weight: 400; }
      .dsh-sst-row-meta { overflow: hidden; text-overflow: ellipsis; white-space: nowrap;
        color: var(--dsw-alias-label-tertiary); font-size: 11px; }
      .dsh-sst-row-actions { display: flex; align-items: center; flex-wrap: wrap; gap: 6px;
        justify-content: flex-end; }
      .dsh-sst-row-actions .dsh-sst-btn { min-height: 28px; padding: 3px 9px; }
      .dsh-sst-file { display: none; }
      .dsh-sst-toggle-row { display: flex; align-items: flex-start; justify-content: space-between; gap: 16px; }
      .dsh-sst-toggle-copy { display: flex; flex-direction: column; gap: 2px; min-width: 0; }
      .dsh-sst-switch-wrap { display: inline-flex; align-items: center; gap: 8px; flex: none;
        align-self: center; font-size: 11px; color: var(--dsw-alias-label-secondary); white-space: nowrap; }
      .dsh-sst-switch { position: relative; flex: none; width: 42px; height: 25px; padding: 0; margin: 0;
        border: 0; border-radius: 999px; cursor: pointer; appearance: none;
        background: rgba(120,120,128,.32); transition: background-color .22s ease; }
      .dsh-sst-switch::after { content: ""; position: absolute; top: 2px; left: 2px; width: 21px; height: 21px;
        border-radius: 50%; background: #fff; box-shadow: 0 2px 4px rgba(0,0,0,.22);
        transition: transform .22s cubic-bezier(.22,.61,.36,1); }
      .dsh-sst-switch[aria-checked="true"] { background: var(--dsw-alias-state-success-primary); }
      .dsh-sst-switch[aria-checked="true"]::after { transform: translateX(17px); }
      .dsh-sst-switch:disabled { opacity: .55; cursor: default; }
      .dsh-sst-font { display: flex; flex-direction: column; gap: 8px; padding-top: 4px;
        border-top: .5px solid var(--dsw-alias-border-l2); }
      .dsh-sst-range { box-sizing: border-box; width: 100%; accent-color: var(--dsw-alias-brand-primary);
        cursor: pointer; }
      .dsh-sst-preview { padding: 9px 10px; border-radius: 8px; line-height: 1.55;
        background: var(--dsw-alias-bg-layer-2, transparent); color: var(--dsw-alias-label-secondary);
        border: .5px solid var(--dsw-alias-border-l1); }
      .dsh-sst-actions { display: flex; align-items: center; flex-wrap: wrap; gap: 8px; }
      .dsh-sst-btn { appearance: none; min-height: 32px; padding: 5px 12px; border-radius: 999px;
        border: 1px solid var(--dsw-alias-border-l2); background: transparent;
        color: var(--dsw-alias-label-primary); font: inherit; font-size: 12px; cursor: pointer; }
      .dsh-sst-btn:hover:not(:disabled) { background: var(--dsw-alias-interactive-bg-hover); }
      .dsh-sst-btn:disabled, .dsh-sst-select:disabled, .dsh-sst-prompt:disabled { opacity: .55; cursor: default; }
      .dsh-sst-btn-primary { border-color: var(--dsw-alias-brand-primary);
        background: var(--dsw-alias-brand-primary);
        color: var(--dsw-alias-label-primary-foreground, var(--dsw-alias-bg-base)); font-weight: 600; }
      .dsh-sst-btn-primary:hover:not(:disabled) {
        background: color-mix(in srgb, var(--dsw-alias-brand-primary) 88%, var(--dsw-alias-label-primary)); }
      .dsh-sst-message { padding: 8px 10px; border-radius: 10px;
        background: var(--dsw-alias-bg-layer-2); color: var(--dsw-alias-label-secondary); font-size: 12px; }
      .dsh-sst-message[data-tone="ok"] { color: var(--dsw-alias-state-success-primary); }
      .dsh-sst-message[data-tone="warn"] { color: var(--dsw-alias-state-warn-primary); }
      .dsh-sst-message[data-tone="err"] { color: var(--dsw-alias-state-error-primary); }
      .dsh-sst-result { box-sizing: border-box; margin: 0; padding: 10px 12px; border-radius: 9px;
        background: var(--dsw-alias-bg-layer-2); color: var(--dsw-alias-label-primary);
        font: inherit; font-size: 12px; line-height: 1.7; white-space: pre-wrap;
        overflow-wrap: anywhere; }
      .dsh-sst-empty { padding: 18px 12px; text-align: center; border: 1px dashed var(--dsw-alias-border-l2);
        border-radius: 10px; color: var(--dsw-alias-label-tertiary); font-size: 12px; }
      .dsh-sst-recent-entry { display: flex; align-items: center; justify-content: space-between;
        gap: 16px; }
      .dsh-sst-recent-entry-copy { display: flex; flex-direction: column; gap: 3px; min-width: 0; }
      .dsh-sst-recent-entry .dsh-sst-btn { flex: none; }
      .dsh-sst-recent-drawer { position: fixed; z-index: 1050; display: flex; min-width: 0;
        animation: dsh-sst-drawer-in .18s ease; }
      .dsh-sst-recent-drawer[hidden] { display: none; }
      .dsh-sst-recent-drawer-panel { display: flex; flex-direction: column; width: 100%; height: 100%;
        min-width: 0; overflow: hidden; border-radius: 16px;
        border: .5px solid var(--dsw-alias-border-l2, var(--dsw-alias-border-l1));
        background: var(--dsw-alias-settings-card-fill, var(--dsw-alias-bg-layer-1));
        box-shadow: 0 18px 48px rgba(0,0,0,.28); }
      @keyframes dsh-sst-drawer-in {
        from { transform: translateX(14px); opacity: 0; }
        to { transform: none; opacity: 1; }
      }
      .dsh-sst-recent-drawer-head { flex: none; display: flex; align-items: center;
        justify-content: space-between; gap: 12px; padding: 12px 14px 10px 16px;
        border-bottom: .5px solid var(--dsw-alias-border-l2, var(--dsw-alias-border-l1)); }
      .dsh-sst-recent-drawer-title { margin: 0; font-size: 13px; line-height: 20px; font-weight: 600; }
      .dsh-sst-recent-drawer-close { appearance: none; flex: none; border: 0; border-radius: 7px;
        padding: 3px 7px; background: transparent; color: var(--dsw-alias-label-secondary);
        font: inherit; font-size: 17px; line-height: 1; cursor: pointer; }
      .dsh-sst-recent-drawer-close:hover,
      .dsh-sst-recent-drawer-close:focus-visible {
        background: var(--dsw-alias-interactive-bg-hover, rgba(127,127,127,.12));
        color: var(--dsw-alias-label-primary); outline: none; }
      .dsh-sst-recent-drawer-body { flex: 1; min-height: 0; overflow: auto; padding: 12px 14px 16px; }
      .dsh-sst-recent-drawer-body .dsh-sst-result { max-height: none; }
      .dsh-sst-ok { color: var(--dsw-alias-state-success-primary); }
      .dsh-sst-warn { color: var(--dsw-alias-state-warn-primary); }
      .dsh-sst-err { color: var(--dsw-alias-state-error-primary); }
      .dsh-sst-key:focus-visible, .dsh-sst-select:focus-visible, .dsh-sst-prompt:focus-visible,
      .dsh-sst-btn:focus-visible, .dsh-sst-switch:focus-visible, .dsh-sst-range:focus-visible {
        outline: 2px solid var(--dsw-alias-brand-primary); outline-offset: 1px; }
      @media (max-width: 720px) {
        .dsh-sst-recent-drawer { inset: 0 !important; width: auto !important; height: auto !important; }
        .dsh-sst-recent-drawer-panel { border: 0; border-radius: 0; }
      }
      @media (max-width: 560px) {
        .dsh-sst-recent-entry { align-items: stretch; flex-direction: column; gap: 8px; }
        .dsh-sst-toggle-row { align-items: stretch; flex-direction: column; gap: 8px; }
        .dsh-sst-row { grid-template-columns: minmax(0, 1fr); }
        .dsh-sst-row .dsh-sst-btn { justify-self: start; }
        .dsh-sst-row-actions { justify-content: flex-start; }
      }
    `;

    const hostBase = () => {
      const origin = globalThis.location && globalThis.location.origin;
      return origin && origin !== "null" ? origin : "http://dsh.internal";
    };

    async function call(path, { method = "GET", body, signal } = {}) {
      const response = await fetch(hostBase() + API_BASE + path, {
        method,
        cache: "no-store",
        signal,
        headers: body ? { "content-type": "application/json" } : undefined,
        body: body ? JSON.stringify(body) : undefined,
      });
      let payload = null;
      try {
        payload = await response.json();
      } catch {
        // Preserve the HTTP status even when the Host did not return JSON.
      }
      if (!response.ok || !payload || payload.ok !== true) {
        const error = new Error((payload && payload.error) || `HTTP ${response.status}`);
        error.status = response.status;
        error.code = payload && payload.code ? String(payload.code) : "";
        throw error;
      }
      return payload;
    }

    const msgOf = (error) => String((error && error.message) || error || "");

    const el = (doc, tag, className, text) => {
      const node = doc.createElement(tag);
      if (className) node.className = className;
      if (text !== undefined && text !== null) node.textContent = String(text);
      return node;
    };

    const setText = (node, value) => {
      const next = value === undefined || value === null ? "" : String(value);
      if (node.textContent !== next) node.textContent = next;
    };
    const setClass = (node, value) => {
      if (node.className !== value) node.className = value;
    };
    const setAttr = (node, name, value) => {
      const next = String(value);
      if (node.getAttribute(name) !== next) node.setAttribute(name, next);
    };
    const setDisabled = (node, disabled) => {
      const next = Boolean(disabled);
      if (node.disabled !== next) node.disabled = next;
      setAttr(node, "aria-disabled", next ? "true" : "false");
    };
    const setHidden = (node, hidden) => {
      node.hidden = Boolean(hidden);
    };

    function createButton(doc, label, className = "dsh-sst-btn") {
      const button = el(doc, "button", className, label);
      button.type = "button";
      return button;
    }

    function createSwitch(doc, label) {
      const button = el(doc, "button", "dsh-sst-switch");
      button.type = "button";
      button.setAttribute("role", "switch");
      button.setAttribute("aria-checked", "false");
      button.setAttribute("aria-label", label);
      button.addEventListener("keydown", (event) => {
        if (event.key !== " " && event.key !== "Spacebar" && event.key !== "Enter") return;
        event.preventDefault();
        button.click();
      });
      return button;
    }

    function screenshotRecentDrawer(doc, t) {
      const key = "__DSH_SCREENSHOT_RECENT_DRAWER__";
      const existing = globalThis[key];
      if (existing && existing.version === 1 && existing.doc === doc) return existing;
      if (existing && typeof existing.destroy === "function") existing.destroy();

      const root = el(doc, "div", "dsh-sst-recent-drawer");
      root.hidden = true;
      root.setAttribute("aria-hidden", "true");
      const panel = el(doc, "div", "dsh-sst-recent-drawer-panel");
      panel.setAttribute("role", "dialog");
      panel.setAttribute("aria-modal", "false");
      panel.setAttribute("aria-label", t("shotsRecentDrawerTitle"));
      const head = el(doc, "div", "dsh-sst-recent-drawer-head");
      const title = el(doc, "h3", "dsh-sst-recent-drawer-title", t("shotsRecentDrawerTitle"));
      const closeButton = createButton(
        doc,
        "×",
        "dsh-sst-recent-drawer-close",
      );
      closeButton.setAttribute("aria-label", t("shotsRecentClose"));
      head.appendChild(title);
      head.appendChild(closeButton);
      const body = el(doc, "div", "dsh-sst-recent-drawer-body");
      panel.appendChild(head);
      panel.appendChild(body);
      root.appendChild(panel);
      doc.body.appendChild(root);

      let open = false;
      let returnFocus = null;
      const viewportSize = () => ({
        width: Number(globalThis.innerWidth) || 1280,
        height: Number(globalThis.innerHeight) || 800,
      });
      const position = () => {
        const viewport = viewportSize();
        if (viewport.width <= 720) {
          root.style.left = "0";
          root.style.top = "0";
          root.style.width = `${viewport.width}px`;
          root.style.height = `${viewport.height}px`;
          return;
        }
        const dialog = doc.querySelector('[data-shortcut-modal="settings"]');
        const rect =
          dialog && typeof dialog.getBoundingClientRect === "function"
            ? dialog.getBoundingClientRect()
            : null;
        const usableRect =
          rect && Number.isFinite(rect.right) && Number.isFinite(rect.top)
            ? rect
            : { right: viewport.width - 16, top: 16, width: 860, height: viewport.height - 32 };
        const width = Math.max(
          300,
          Math.min(400, Math.round((Number(usableRect.width) || 860) * 0.34)),
        );
        const margin = 12;
        let left = Number(usableRect.right) + 10;
        if (left + width > viewport.width - margin) left = viewport.width - margin - width;
        left = Math.max(margin, left);
        const top = Math.max(margin, Number(usableRect.top) || margin);
        const availableHeight = Math.max(
          280,
          Math.min(Number(usableRect.height) || viewport.height - 24, viewport.height - top - margin),
        );
        root.style.left = `${Math.round(left)}px`;
        root.style.top = `${Math.round(top)}px`;
        root.style.width = `${width}px`;
        root.style.height = `${Math.round(availableHeight)}px`;
      };
      const onResize = () => {
        if (open) position();
      };
      const onKeydown = (event) => {
        if (open && event.key === "Escape") close();
      };
      const close = () => {
        if (!open) return;
        open = false;
        root.hidden = true;
        root.setAttribute("aria-hidden", "true");
        body.replaceChildren();
        globalThis.removeEventListener?.("resize", onResize);
        doc.removeEventListener?.("keydown", onKeydown, true);
        if (returnFocus && returnFocus.isConnected !== false && typeof returnFocus.focus === "function") {
          returnFocus.focus();
        }
        returnFocus = null;
        drawer.onClose?.();
      };
      const drawer = {
        doc,
        version: 1,
        onClose: null,
        isOpen: () => open,
        open(content, focusTarget) {
          if (!open) {
            returnFocus =
              focusTarget || (doc.activeElement && typeof doc.activeElement.focus === "function"
                ? doc.activeElement
                : null);
          }
          body.replaceChildren(content);
          open = true;
          root.hidden = false;
          root.setAttribute("aria-hidden", "false");
          position();
          globalThis.addEventListener?.("resize", onResize);
          doc.addEventListener?.("keydown", onKeydown, true);
          closeButton.focus?.();
        },
        close,
        destroy() {
          close();
          root.remove();
          if (globalThis[key] === drawer) delete globalThis[key];
        },
      };
      closeButton.addEventListener("click", close);
      globalThis[key] = drawer;
      return drawer;
    }

    function ScreenshotTranslatorIcon({ size = 18, active = false }) {
      return react.createElement(
        "svg",
        {
          width: size,
          height: size,
          viewBox: "0 0 24 24",
          fill: "none",
          stroke: "currentColor",
          strokeWidth: active ? 1.9 : 1.7,
          strokeLinecap: "round",
          strokeLinejoin: "round",
          "aria-hidden": "true",
          focusable: "false",
        },
        react.createElement("path", { d: "M4 8V5a1 1 0 0 1 1-1h3" }),
        react.createElement("path", { d: "M16 4h3a1 1 0 0 1 1 1v3" }),
        react.createElement("path", { d: "M20 16v3a1 1 0 0 1-1 1h-3" }),
        react.createElement("path", { d: "M8 20H5a1 1 0 0 1-1-1v-3" }),
        react.createElement("path", { d: "M8 9h8" }),
        react.createElement("path", { d: "M8 12h5" }),
        react.createElement("path", { d: "M8 15h7" }),
      );
    }

    function mountScreenshotTranslatorPage(host, doc, t, tf) {
      if (!host || !doc) return () => {};

      const lifecycle = new AbortController();
      const root = el(doc, "div", "dsh-sst-page");
      host.appendChild(root);

      const state = {
        disposed: false,
        loading: true,
        saving: false,
        modelSaving: "",
        hotkeySaving: false,
        promptSaving: false,
        capturing: false,
        dictionaryImporting: false,
        dictionaryImportingName: "",
        dictionaryOpeningFolder: false,
        dictionaryUpdatingId: "",
        dictionaryMaxBytes: 300 * 1024 * 1024,
        settings: null,
        models: null,
        dictionaries: [],
        status: null,
        recent: [],
        recording: false,
        draftHotkey: "",
        draftOcrModel: "",
        draftAnalysisModel: "",
        draftShowBubble: true,
        draftHoverLookup: true,
        draftSelectionLookup: true,
        draftFontScale: 110,
        defaultPrompt: "",
        expandedResultId: null,
        expandedResult: "",
        recentOpenRequest: 0,
      };

      const head = el(doc, "header", "dsh-sst-head");
      const titleRow = el(doc, "div", "dsh-sst-card-head");
      titleRow.appendChild(el(doc, "h2", "dsh-sst-title", t("shotsTitle")));
      const globalStatus = el(doc, "span", "dsh-sst-status", t("shotsLoading"));
      globalStatus.setAttribute("role", "status");
      globalStatus.setAttribute("aria-live", "polite");
      titleRow.appendChild(globalStatus);
      head.appendChild(titleRow);
      head.appendChild(el(doc, "p", "dsh-sst-subtitle", t("shotsSubtitle")));
      root.appendChild(head);

      const statusCard = el(doc, "section", "dsh-sst-card");
      const statusHead = el(doc, "div", "dsh-sst-card-head");
      statusHead.appendChild(el(doc, "h3", "dsh-sst-card-title", t("shotsStatus")));
      const statusDetail = el(doc, "span", "dsh-sst-status", t("shotsLoading"));
      statusHead.appendChild(statusDetail);
      statusCard.appendChild(statusHead);
      const busyNote = el(doc, "p", "dsh-sst-hint", "");
      busyNote.hidden = true;
      statusCard.appendChild(busyNote);
      root.appendChild(statusCard);

      const hotkeyCard = el(doc, "section", "dsh-sst-card");
      hotkeyCard.appendChild(el(doc, "h3", "dsh-sst-card-title", t("shotsHotkey")));
      const hotkeyButton = el(doc, "button", "dsh-sst-key", "");
      hotkeyButton.type = "button";
      hotkeyButton.setAttribute("aria-label", t("shotsHotkey"));
      hotkeyButton.setAttribute("aria-describedby", "dsh-sst-hotkey-hint");
      hotkeyCard.appendChild(hotkeyButton);
      const hotkeyPreset = el(doc, "select", "dsh-sst-select");
      hotkeyPreset.setAttribute("aria-label", t("shotsHotkeyPreset"));
      const emptyPreset = el(doc, "option", null, t("shotsHotkeyPreset"));
      emptyPreset.value = "";
      emptyPreset.disabled = true;
      emptyPreset.selected = true;
      hotkeyPreset.appendChild(emptyPreset);
      for (const value of [
        "Ctrl+Alt+D",
        "Alt+Z",
        "Alt+Q",
        "Ctrl+Alt+Q",
        "Ctrl+Shift+S",
        "Ctrl+Alt+Shift+F11",
      ]) {
        const option = el(doc, "option", null, value);
        option.value = value;
        hotkeyPreset.appendChild(option);
      }
      hotkeyCard.appendChild(hotkeyPreset);
      const hotkeyApply = createButton(doc, t("shotsHotkeyApply"));
      hotkeyCard.appendChild(hotkeyApply);
      const hotkeyHint = el(doc, "p", "dsh-sst-hint", t("shotsHotkeyHint"));
      hotkeyHint.id = "dsh-sst-hotkey-hint";
      hotkeyCard.appendChild(hotkeyHint);
      root.appendChild(hotkeyCard);

      const modelCard = el(doc, "section", "dsh-sst-card");
      const modelHead = el(doc, "div", "dsh-sst-card-head");
      modelHead.appendChild(el(doc, "h3", "dsh-sst-card-title", t("shotsModel")));
      const modelState = el(doc, "span", "dsh-sst-hint", t("shotsModelLoading"));
      modelHead.appendChild(modelState);
      modelCard.appendChild(modelHead);
      const makeModelField = (label, hint) => {
        const field = el(doc, "div", "dsh-sst-model-field");
        field.appendChild(el(doc, "div", "dsh-sst-model-label", label));
        const select = el(doc, "select", "dsh-sst-select");
        select.setAttribute("aria-label", label);
        field.appendChild(select);
        const current = el(doc, "div", "dsh-sst-model-current");
        field.appendChild(current);
        field.appendChild(el(doc, "p", "dsh-sst-hint", hint));
        modelCard.appendChild(field);
        return { select, current };
      };
      const ocrModelField = makeModelField(t("shotsModelOcr"), t("shotsModelOcrHint"));
      const analysisModelField = makeModelField(
        t("shotsModelAnalysis"),
        t("shotsModelAnalysisHint"),
      );
      const modelSelect = ocrModelField.select;
      const ocrModelCurrent = ocrModelField.current;
      const analysisModelSelect = analysisModelField.select;
      const analysisModelCurrent = analysisModelField.current;
      root.appendChild(modelCard);

      const dictionaryCard = el(doc, "section", "dsh-sst-card");
      const dictionaryHead = el(doc, "div", "dsh-sst-card-head");
      dictionaryHead.appendChild(el(doc, "h3", "dsh-sst-card-title", t("shotsDictionaryTitle")));
      const dictionaryHeadActions = el(doc, "div", "dsh-sst-switch-wrap");
      const dictionaryState = el(doc, "span", "dsh-sst-hint", "");
      dictionaryHeadActions.appendChild(dictionaryState);
      dictionaryHeadActions.appendChild(el(doc, "span", "dsh-sst-prompt-hint", t("shotsDictionaryAll")));
      const dictionaryAllSwitch = createSwitch(doc, t("shotsDictionaryAll"));
      dictionaryHeadActions.appendChild(dictionaryAllSwitch);
      dictionaryHead.appendChild(dictionaryHeadActions);
      dictionaryCard.appendChild(dictionaryHead);
      dictionaryCard.appendChild(el(doc, "p", "dsh-sst-hint", t("shotsDictionaryHint")));
      const dictionaryFile = el(doc, "input", "dsh-sst-file", "");
      dictionaryFile.type = "file";
      dictionaryFile.accept =
        ".zip,.csv,.db,.sqlite,.sqlite3,application/zip,text/csv,application/vnd.sqlite3,application/x-sqlite3";
      dictionaryFile.setAttribute("aria-label", t("shotsDictionaryImport"));
      dictionaryCard.appendChild(dictionaryFile);
      const dictionaryActions = el(doc, "div", "dsh-sst-actions");
      const dictionaryImport = createButton(doc, t("shotsDictionaryImport"));
      const dictionaryOpenFolder = createButton(doc, t("shotsDictionaryOpenFolder"));
      dictionaryActions.appendChild(dictionaryImport);
      dictionaryActions.appendChild(dictionaryOpenFolder);
      dictionaryCard.appendChild(dictionaryActions);
      const dictionaryList = el(doc, "ul", "dsh-sst-list");
      dictionaryCard.appendChild(dictionaryList);
      const dictionaryEmpty = el(doc, "div", "dsh-sst-empty", t("shotsDictionaryEmpty"));
      dictionaryCard.appendChild(dictionaryEmpty);
      root.appendChild(dictionaryCard);

      const promptCard = el(doc, "section", "dsh-sst-card");
      const promptHead = el(doc, "div", "dsh-sst-card-head");
      promptHead.appendChild(el(doc, "h3", "dsh-sst-card-title", t("shotsPromptTitle")));
      const promptState = el(doc, "span", "dsh-sst-hint", "");
      promptHead.appendChild(promptState);
      promptCard.appendChild(promptHead);
      const defaultPromptDetails = el(doc, "details", "dsh-sst-default-prompt");
      defaultPromptDetails.open = true;
      defaultPromptDetails.appendChild(el(doc, "summary", null, t("shotsPromptDefaultTitle")));
      const defaultPromptText = el(doc, "pre", null, t("shotsPromptDefaultMissing"));
      defaultPromptDetails.appendChild(defaultPromptText);
      promptCard.appendChild(defaultPromptDetails);
      const promptLabel = el(doc, "div", "dsh-sst-prompt-label");
      promptLabel.appendChild(el(doc, "span", null, t("shotsPromptCustomTitle")));
      const promptCount = el(doc, "span", "dsh-sst-prompt-hint", tf("shotsPromptCounter", { count: 0 }));
      promptLabel.appendChild(promptCount);
      promptCard.appendChild(promptLabel);
      const promptInput = el(doc, "textarea", "dsh-sst-prompt", "");
      promptInput.maxLength = 6000;
      promptInput.rows = 6;
      promptInput.placeholder = t("shotsPromptPlaceholder");
      promptInput.setAttribute("aria-label", t("shotsPromptCustomTitle"));
      promptCard.appendChild(promptInput);
      promptCard.appendChild(el(doc, "p", "dsh-sst-hint", t("shotsPromptHint")));
      const promptActions = el(doc, "div", "dsh-sst-actions");
      const promptSave = createButton(doc, t("shotsPromptSave"));
      const promptReset = createButton(doc, t("shotsPromptReset"));
      promptActions.appendChild(promptSave);
      promptActions.appendChild(promptReset);
      promptCard.appendChild(promptActions);
      root.appendChild(promptCard);

      const behaviorCard = el(doc, "section", "dsh-sst-card");
      behaviorCard.appendChild(el(doc, "h3", "dsh-sst-card-title", t("shotsInteractionTitle")));
      const makeInteractionToggle = (label, hint) => {
        const row = el(doc, "div", "dsh-sst-toggle-row");
        const copy = el(doc, "div", "dsh-sst-toggle-copy");
        copy.appendChild(el(doc, "div", "dsh-sst-card-title", label));
        copy.appendChild(el(doc, "p", "dsh-sst-hint", hint));
        row.appendChild(copy);
        const toggle = createSwitch(doc, label);
        row.appendChild(toggle);
        behaviorCard.appendChild(row);
        return toggle;
      };
      const bubbleSwitch = makeInteractionToggle(t("shotsShowBubble"), t("shotsShowBubbleHint"));
      const hoverSwitch = makeInteractionToggle(t("shotsHoverLookup"), t("shotsHoverLookupHint"));
      const selectionSwitch = makeInteractionToggle(
        t("shotsSelectionLookup"),
        t("shotsSelectionLookupHint"),
      );
      const fontControl = el(doc, "div", "dsh-sst-font");
      const fontHead = el(doc, "div", "dsh-sst-prompt-label");
      fontHead.appendChild(el(doc, "span", null, t("shotsFontSize")));
      const fontValue = el(doc, "span", "dsh-sst-prompt-hint", "110%");
      fontHead.appendChild(fontValue);
      fontControl.appendChild(fontHead);
      const fontInput = el(doc, "input", "dsh-sst-range");
      fontInput.type = "range";
      fontInput.min = "80";
      fontInput.max = "160";
      fontInput.step = "5";
      fontInput.value = "110";
      fontInput.setAttribute("aria-label", t("shotsFontSize"));
      fontControl.appendChild(fontInput);
      const fontPreview = el(doc, "div", "dsh-sst-preview", t("shotsFontSizePreview"));
      fontControl.appendChild(fontPreview);
      fontControl.appendChild(el(doc, "p", "dsh-sst-hint", t("shotsFontSizeHint")));
      behaviorCard.appendChild(fontControl);
      root.appendChild(behaviorCard);

      const actions = el(doc, "div", "dsh-sst-actions");
      const saveButton = createButton(doc, t("shotsSave"), "dsh-sst-btn dsh-sst-btn-primary");
      const captureButton = createButton(doc, t("shotsCapture"));
      const retryButton = createButton(doc, t("shotsRetry"));
      actions.appendChild(saveButton);
      actions.appendChild(captureButton);
      actions.appendChild(retryButton);
      root.appendChild(actions);

      const message = el(doc, "div", "dsh-sst-message", "");
      message.setAttribute("role", "status");
      message.setAttribute("aria-live", "polite");
      message.hidden = true;
      root.appendChild(message);

      const recentCard = el(doc, "section", "dsh-sst-card");
      const recentHead = el(doc, "div", "dsh-sst-card-head");
      recentHead.appendChild(el(doc, "h3", "dsh-sst-card-title", t("shotsRecent")));
      const recentCount = el(doc, "span", "dsh-sst-hint", "");
      recentHead.appendChild(recentCount);
      recentCard.appendChild(recentHead);
      const recentEntry = el(doc, "div", "dsh-sst-recent-entry");
      const recentEntryCopy = el(doc, "div", "dsh-sst-recent-entry-copy");
      recentEntryCopy.appendChild(el(doc, "p", "dsh-sst-hint", t("shotsRecentHint")));
      recentEntry.appendChild(recentEntryCopy);
      const recentOpen = createButton(doc, t("shotsRecentOpen"));
      recentOpen.setAttribute("aria-label", t("shotsRecentOpen"));
      recentOpen.setAttribute("aria-haspopup", "dialog");
      recentOpen.setAttribute("aria-expanded", "false");
      recentEntry.appendChild(recentOpen);
      recentCard.appendChild(recentEntry);
      root.appendChild(recentCard);

      const recentList = el(doc, "ul", "dsh-sst-list");
      const recentEmpty = el(doc, "div", "dsh-sst-empty", t("shotsRecentEmpty"));
      const resultBox = el(doc, "pre", "dsh-sst-result", "");
      resultBox.hidden = true;
      const recentDrawerContent = el(doc, "div", "dsh-sst-recent-drawer-content");
      recentDrawerContent.appendChild(recentList);
      recentDrawerContent.appendChild(recentEmpty);
      recentDrawerContent.appendChild(resultBox);
      const recentDrawer = screenshotRecentDrawer(doc, t);
      recentDrawer.onClose = () => recentOpen.setAttribute("aria-expanded", "false");
      recentOpen.addEventListener("click", () => {
        recentDrawer.open(recentDrawerContent, recentOpen);
        recentOpen.setAttribute("aria-expanded", "true");
      });

      const modifierNames = new Set(["Ctrl", "Alt", "Shift", "Win"]);
      const keyNames = new Map([
        [" ", "Space"],
        ["Spacebar", "Space"],
        ["Escape", "Escape"],
        ["Backspace", "Backspace"],
        ["ArrowUp", "Up"],
        ["ArrowDown", "Down"],
        ["ArrowLeft", "Left"],
        ["ArrowRight", "Right"],
        ["PageUp", "PgUp"],
        ["PageDown", "PgDn"],
        ["Enter", "Enter"],
        ["Tab", "Tab"],
        ["Home", "Home"],
        ["End", "End"],
        ["Insert", "Insert"],
        ["Delete", "Delete"],
        ["PrintScreen", "PrintScreen"],
      ]);
      const punctuationCodes = new Map([
        ["Minus", "Minus"],
        ["Equal", "Equal"],
        ["BracketLeft", "BracketLeft"],
        ["BracketRight", "BracketRight"],
        ["Backslash", "Backslash"],
        ["Semicolon", "Semicolon"],
        ["Quote", "Quote"],
        ["Comma", "Comma"],
        ["Period", "Period"],
        ["Slash", "Slash"],
        ["Backquote", "Backquote"],
        ["NumpadMultiply", "Multiply"],
        ["NumpadAdd", "Add"],
        ["NumpadSubtract", "Subtract"],
        ["NumpadDecimal", "Decimal"],
        ["NumpadDivide", "Divide"],
      ]);

      function eventKeyName(event) {
        if (keyNames.has(event.key)) return keyNames.get(event.key);
        if (/^F(?:[1-9]|1[0-9]|2[0-4])$/i.test(event.key)) return event.key.toUpperCase();
        if (/^Key[A-Z]$/.test(event.code || "")) return event.code.slice(3);
        if (/^Digit[0-9]$/.test(event.code || "")) return event.code.slice(5);
        if (punctuationCodes.has(event.code || "")) return punctuationCodes.get(event.code);
        if (/^Numpad[0-9]$/.test(event.code || "")) return event.code;
        if (/^[A-Z0-9]$/i.test(event.key || "")) return event.key.toUpperCase();
        return "";
      }

      function hotkeyFromEvent(event) {
        const key = eventKeyName(event);
        if (!key) return "";
        const modifiers = [];
        if (event.ctrlKey) modifiers.push("Ctrl");
        if (event.altKey) modifiers.push("Alt");
        if (event.shiftKey) modifiers.push("Shift");
        if (event.metaKey) modifiers.push("Win");
        return modifiers.length ? [...modifiers, key].join("+") : "";
      }

      function isHotkeyValid(value) {
        const parts = String(value || "").split("+").map((part) => part.trim()).filter(Boolean);
        if (parts.length < 2) return false;
        if (!parts.slice(0, -1).every((part) => modifierNames.has(part))) return false;
        const last = parts.at(-1);
        return (
          /^[A-Z0-9]$/.test(last) ||
          /^F(?:[1-9]|1[0-9]|2[0-4])$/.test(last) ||
          /^Numpad[0-9]$/.test(last) ||
          [
            "Space",
            "Up",
            "Down",
            "Left",
            "Right",
            "PgUp",
            "PgDn",
            "PageUp",
            "PageDown",
            "Enter",
            "Tab",
            "Home",
            "End",
            "Insert",
            "Delete",
            "Backspace",
            "Escape",
            "Minus",
            "Equal",
            "BracketLeft",
            "BracketRight",
            "Backslash",
            "Semicolon",
            "Quote",
            "Comma",
            "Period",
            "Slash",
            "Backquote",
            "Multiply",
            "Add",
            "Separator",
            "Subtract",
            "Decimal",
            "Divide",
            "PrintScreen",
            "Pause",
            "CapsLock",
            "NumLock",
            "ScrollLock",
          ].includes(last)
        );
      }

      function setMessage(value, tone = "ok") {
        setText(message, value || "");
        if (value) {
          message.dataset.tone = tone;
          message.hidden = false;
        } else {
          delete message.dataset.tone;
          message.hidden = true;
        }
      }

      function setStatusPill(node, label, tone) {
        setText(node, label);
        setClass(node, `dsh-sst-status${tone ? ` ${tone}` : ""}`);
      }

      function settingsFrom(payload) {
        const raw = payload && payload.settings ? payload.settings : payload;
        const optionalString = (key) =>
          raw && Object.hasOwn(raw, key) ? String(raw[key] || "") : null;
        const legacyProvider = optionalString("provider") || "";
        const legacyModel = optionalString("model") || "";
        const analysisProvider = optionalString("analysisProvider") ?? legacyProvider;
        const analysisModel = optionalString("analysisModel") ?? legacyModel;
        const ocrProvider = optionalString("ocrProvider") ?? legacyProvider;
        const ocrModel = optionalString("ocrModel") ?? legacyModel;
        return {
          hotkey: String(raw && raw.hotkey ? raw.hotkey : "Ctrl+Alt+D"),
          ocrProvider,
          ocrModel,
          analysisProvider,
          analysisModel,
          // The legacy pair remains an exact alias of the analysis route.
          provider: analysisProvider,
          model: analysisModel,
          reasoningEffort: raw && raw.reasoningEffort ? String(raw.reasoningEffort) : "",
          showBubble: raw ? raw.showBubble !== false : true,
          hoverLookup: raw ? raw.hoverLookup !== false : true,
          selectionLookup: raw ? raw.selectionLookup !== false : true,
          fontScale:
            raw && Number.isInteger(Number(raw.fontScale))
              ? Math.max(80, Math.min(160, Number(raw.fontScale)))
              : 110,
          customInstructions:
            raw && raw.customInstructions ? String(raw.customInstructions) : "",
        };
      }

      function modelCapability(model) {
        if (!model || typeof model !== "object") return "unknown";
        if (
          model.imageCapability === "supported" ||
          model.image === true ||
          model.supportsImage === true ||
          model.vision === true
        ) {
          return "supported";
        }
        if (model.imageCapability === "unsupported" || model.image === false) return "unsupported";
        if (Array.isArray(model.inputModalities)) {
          return model.inputModalities.includes("image") ? "supported" : "unsupported";
        }
        return "unknown";
      }

      function modelValue(provider, model) {
        return provider && model ? JSON.stringify([String(provider), String(model)]) : "";
      }

      function modelPair(value) {
        try {
          const pair = value ? JSON.parse(value) : null;
          return Array.isArray(pair) && pair.length === 2 ? pair.map(String) : null;
        } catch {
          return null;
        }
      }

      function selectedModelValue(select, draft, provider, model) {
        if (draft) return draft;
        if (select.value) return select.value;
        return modelValue(provider, model);
      }

      function selectionBody(ocrPair, analysisPair) {
        const [ocrProvider, ocrModel] = ocrPair;
        const [analysisProvider, analysisModel] = analysisPair;
        return {
          ocrProvider: String(ocrProvider),
          ocrModel: String(ocrModel),
          analysisProvider: String(analysisProvider),
          analysisModel: String(analysisModel),
          provider: String(analysisProvider),
          model: String(analysisModel),
          reasoningEffort: "",
        };
      }

      function syncDraftModels() {
        state.draftOcrModel = modelValue(
          state.settings?.ocrProvider,
          state.settings?.ocrModel,
        );
        state.draftAnalysisModel = modelValue(
          state.settings?.analysisProvider,
          state.settings?.analysisModel,
        );
      }

      function providerGroups() {
        const groups = state.models && Array.isArray(state.models.providers) ? state.models.providers : [];
        if (groups.length) return groups;
        const flat = state.models && Array.isArray(state.models.models) ? state.models.models : [];
        const byProvider = new Map();
        for (const model of flat) {
          const provider = String(model.provider || "");
          if (!provider) continue;
          if (!byProvider.has(provider)) {
            byProvider.set(provider, {
              provider,
              providerName: provider,
              models: [],
            });
          }
          byProvider.get(provider).models.push(model);
        }
        return [...byProvider.values()];
      }

      function modelDisplayText(provider, model) {
        if (!provider || !model) return t("shotsUnavailable");
        for (const group of providerGroups()) {
          const providerId = String(group.id || group.provider || "");
          if (providerId !== provider) continue;
          const entry = (Array.isArray(group.models) ? group.models : []).find(
            (candidate) => String(candidate.id || candidate.model || "") === model,
          );
          if (entry) return `${String(entry.name || model)} · ${provider} / ${model}`;
        }
        return `${provider} / ${model}`;
      }

      function renderModelSelector(kind, select, currentNode, provider, model, draft) {
        select.replaceChildren();
        const wanted = selectedModelValue(select, draft, provider, model);
        let total = 0;
        let selectedPresent = false;
        for (const group of providerGroups()) {
          const models =
            kind === "ocr"
              ? (Array.isArray(group.models) ? group.models : []).filter(
                  (candidate) => modelCapability(candidate) === "supported",
                )
              : Array.isArray(group.models)
                ? group.models
                : [];
          if (!models.length) continue;
          const providerId = String(group.id || group.provider || "");
          const optionGroup = el(doc, "optgroup");
          optionGroup.label = String(group.name || group.providerName || providerId || "DSH");
          for (const entry of models) {
            const id = String(entry.id || entry.model || "");
            if (!id) continue;
            const option = el(doc, "option");
            option.value = modelValue(providerId, id);
            const capability = modelCapability(entry);
            option.dataset.capability = capability;
            option.textContent = `${String(entry.name || id)} · ${providerId} / ${id} · ${
              capability === "supported"
                ? t("shotsModelVision")
                : capability === "unsupported"
                  ? t("shotsModelTextOnly")
                  : t("shotsModelUnknown")
            }`;
            if (option.value === wanted) selectedPresent = true;
            optionGroup.appendChild(option);
            total += 1;
          }
          if (optionGroup.children.length) select.appendChild(optionGroup);
        }

        if (wanted && !selectedPresent) {
          const option = el(doc, "option");
          option.value = wanted;
          const pair = modelPair(wanted);
          option.textContent = `${
            pair ? modelDisplayText(pair[0], pair[1]) : wanted
          } · ${t("shotsUnavailable")}`;
          option.disabled = true;
          select.appendChild(option);
        }

        const currentOption = [...select.options].find((option) => option.value === wanted);
        const preferred = currentOption
          ? wanted
          : [...select.options].find((option) => !option.disabled)?.value;
        if (preferred) select.value = preferred;
        if (kind === "ocr") {
          if (select.value) state.draftOcrModel = select.value;
        } else if (select.value) {
          state.draftAnalysisModel = select.value;
        }

        const currentValue = select.value || wanted;
        let currentPair = null;
        try {
          currentPair = currentValue ? JSON.parse(currentValue) : null;
        } catch {
          currentPair = null;
        }
        setText(
          currentNode,
          tf("shotsModelCurrent", {
            model:
              Array.isArray(currentPair) && currentPair.length === 2
                ? modelDisplayText(String(currentPair[0]), String(currentPair[1]))
                : t("shotsUnavailable"),
          }),
        );
        select.disabled = total === 0 || Boolean(state.modelSaving) || state.saving || state.loading;
        return total;
      }

      function renderModels() {
        const ocrTotal = renderModelSelector(
          "ocr",
          modelSelect,
          ocrModelCurrent,
          state.settings?.ocrProvider,
          state.settings?.ocrModel,
          state.draftOcrModel,
        );
        const analysisTotal = renderModelSelector(
          "analysis",
          analysisModelSelect,
          analysisModelCurrent,
          state.settings?.analysisProvider,
          state.settings?.analysisModel,
          state.draftAnalysisModel,
        );

        let label;
        let tone = "";
        if (state.loading) {
          label = t("shotsModelLoading");
        } else if (state.modelSaving === "ocr") {
          label = t("shotsModelApplyingOcr");
        } else if (state.modelSaving === "analysis") {
          label = t("shotsModelApplyingAnalysis");
        } else if (!ocrTotal && !analysisTotal) {
          label = t("shotsModelEmpty");
          tone = " dsh-sst-warn";
        } else if (!ocrTotal) {
          label = t("shotsModelOcrEmpty");
          tone = " dsh-sst-warn";
        } else if (!analysisTotal) {
          label = t("shotsModelAnalysisEmpty");
          tone = " dsh-sst-warn";
        } else {
          label = `${tf("shotsModelOcrAvailable", { count: ocrTotal })} · ${tf(
            "shotsModelAvailable",
            { count: analysisTotal },
          )}`;
          tone = " dsh-sst-ok";
        }
        setText(modelState, label);
        setClass(modelState, `dsh-sst-hint${tone}`);
      }

      function renderRecent() {
        recentList.replaceChildren();
        const items = Array.isArray(state.recent) ? state.recent : [];
        setText(recentCount, items.length ? String(items.length) : "");
        setHidden(recentEmpty, items.length > 0);
        setHidden(recentList, items.length === 0);
        setHidden(resultBox, !(state.expandedResultId && state.expandedResult));
        if (!state.expandedResultId) setText(resultBox, "");
        for (const item of items) {
          const row = el(doc, "li", "dsh-sst-row");
          const copy = el(doc, "div", "dsh-sst-row-copy");
          const excerpt = String(
            item.excerpt ||
              item.structured?.recognizedText ||
              item.sourceText ||
              item.markdown ||
              item.text ||
              item.error ||
              "",
          )
            .replace(/\s+/g, " ")
            .trim();
          copy.appendChild(
            el(
              doc,
              "span",
              "dsh-sst-row-excerpt",
              excerpt ? excerpt.slice(0, 180) : t("shotsUnavailable"),
            ),
          );
          const whenValue = item.createdAt || item.at;
          const when = whenValue ? new Date(whenValue) : null;
          const whenText = when && Number.isFinite(when.getTime()) ? when.toLocaleString() : "";
          const modelText = [item.provider, item.model].filter(Boolean).join(" / ");
          copy.appendChild(
            el(
              doc,
              "span",
              "dsh-sst-row-meta",
              [whenText, modelText, item.ok === false ? t("shotsFailedShort") : ""]
                .filter(Boolean)
                .join(" · "),
            ),
          );
          row.appendChild(copy);
          const open = createButton(
            doc,
            state.expandedResultId === item.id
              ? t("shotsCloseResult")
              : t("shotsOpenResult"),
          );
          open.addEventListener("click", () => void openRecent(item));
          row.appendChild(open);
          recentList.appendChild(row);
        }
      }

      function dictionaryLanguageLabel(language) {
        const raw = String(language || "unknown");
        const key = `shotsDictionaryLanguage_${raw}`;
        const translated = t(key);
        return translated === key
          ? raw === "unknown"
            ? t("shotsDictionaryLanguage_other")
            : raw
          : translated;
      }

      function dictionaryKindLabel(kind) {
        const raw = String(kind || "yomitan");
        const key = `shotsDictionaryKind_${raw.replace(/-/g, "_")}`;
        const translated = t(key);
        return translated === key ? raw : translated;
      }

      function renderDictionaries() {
        dictionaryList.replaceChildren();
        const items = Array.isArray(state.dictionaries) ? state.dictionaries : [];
        const enabledCount = items.filter((item) => item.enabled).length;
        setText(
          dictionaryState,
          items.length ? tf("shotsDictionaryReady", { enabled: enabledCount, total: items.length }) : "",
        );
        setHidden(dictionaryEmpty, items.length > 0);
        setHidden(dictionaryList, items.length === 0);
        setDisabled(dictionaryImport, state.dictionaryImporting || state.loading);
        setText(
          dictionaryImport,
          state.dictionaryImporting
            ? tf("shotsDictionaryImporting", { name: state.dictionaryImportingName || "" })
            : t("shotsDictionaryImport"),
        );
        setDisabled(dictionaryOpenFolder, state.dictionaryOpeningFolder || state.loading);
        setText(
          dictionaryOpenFolder,
          state.dictionaryOpeningFolder
            ? t("shotsDictionaryOpeningFolder")
            : t("shotsDictionaryOpenFolder"),
        );
        const allEnabled = items.length > 0 && enabledCount === items.length;
        setAttr(dictionaryAllSwitch, "aria-checked", allEnabled ? "true" : "false");
        setAttr(
          dictionaryAllSwitch,
          "aria-label",
          `${t("shotsDictionaryAll")}: ${
            allEnabled ? t("shotsDictionaryActive") : t("shotsDictionaryInactive")
          }`,
        );
        setDisabled(
          dictionaryAllSwitch,
          items.length === 0 || Boolean(state.dictionaryUpdatingId) || state.loading,
        );
        for (const item of items) {
          const row = el(doc, "li", "dsh-sst-row");
          const copy = el(doc, "div", "dsh-sst-row-copy");
          const title = String(item.title || item.id || t("shotsDictionaryTitle"));
          row.title = [item.attribution, item.url].filter(Boolean).join("\n");
          copy.appendChild(el(doc, "span", "dsh-sst-row-name", title));
          const termCount = Number(item.termCount || 0);
          const meta = [
            dictionaryKindLabel(item.kind),
            dictionaryLanguageLabel(item.language),
            tf("shotsDictionaryTerms", { count: termCount.toLocaleString() }),
            item.revision ? `v${item.revision}` : "",
            item.enabled ? t("shotsDictionaryActive") : t("shotsDictionaryInactive"),
          ]
            .filter(Boolean)
            .join(" · ");
          copy.appendChild(el(doc, "span", "dsh-sst-row-meta", meta));
          row.appendChild(copy);
          const rowActions = el(doc, "div", "dsh-sst-row-actions");
          const toggle = createSwitch(doc, title);
          setAttr(toggle, "aria-checked", item.enabled ? "true" : "false");
          setAttr(
            toggle,
            "aria-label",
            `${title}: ${item.enabled ? t("shotsDictionaryActive") : t("shotsDictionaryInactive")}`,
          );
          setDisabled(toggle, Boolean(state.dictionaryUpdatingId));
          toggle.addEventListener("click", () => void setDictionaryEnabled(item, !item.enabled));
          rowActions.appendChild(toggle);
          const remove = createButton(doc, t("shotsDictionaryDelete"));
          setDisabled(remove, Boolean(state.dictionaryUpdatingId));
          remove.addEventListener("click", () => void deleteDictionary(item));
          rowActions.appendChild(remove);
          row.appendChild(rowActions);
          dictionaryList.appendChild(row);
        }
      }

      function statusBusy(status = state.status) {
        return Boolean(
          status &&
            (status.busy === true ||
              status.captureBusy === true ||
              status.helper?.captureBusy === true),
        );
      }

      function renderSettings() {
        setText(
          hotkeyButton,
          state.recording
            ? t("shotsHotkeyListening")
            : state.draftHotkey || t("shotsHotkey"),
        );
        setClass(hotkeyButton, `dsh-sst-key${state.recording ? " dsh-sst-key-listening" : ""}`);
        setDisabled(hotkeyButton, state.saving || state.hotkeySaving || state.loading);
        setDisabled(
          hotkeyApply,
          state.saving || state.hotkeySaving || state.loading || !isHotkeyValid(state.draftHotkey),
        );
        setText(
          hotkeyApply,
          state.hotkeySaving ? t("shotsHotkeyApplying") : t("shotsHotkeyApply"),
        );
        for (const [control, enabled] of [
          [bubbleSwitch, state.draftShowBubble],
          [hoverSwitch, state.draftHoverLookup],
          [selectionSwitch, state.draftSelectionLookup],
        ]) {
          setAttr(control, "aria-checked", enabled ? "true" : "false");
        }
        setAttr(
          bubbleSwitch,
          "aria-label",
          `${t("shotsShowBubble")}: ${
            state.draftShowBubble ? t("shotsBubbleOn") : t("shotsBubbleOff")
          }`,
        );
        setAttr(
          hoverSwitch,
          "aria-label",
          `${t("shotsHoverLookup")}: ${
            state.draftHoverLookup ? t("shotsDictionaryActive") : t("shotsDictionaryInactive")
          }`,
        );
        setAttr(
          selectionSwitch,
          "aria-label",
          `${t("shotsSelectionLookup")}: ${
            state.draftSelectionLookup ? t("shotsDictionaryActive") : t("shotsDictionaryInactive")
          }`,
        );
        if (String(fontInput.value) !== String(state.draftFontScale)) {
          fontInput.value = String(state.draftFontScale);
        }
        setText(fontValue, tf("shotsFontSizeValue", { scale: state.draftFontScale }));
        fontPreview.style.fontSize = `${Math.round((13 * state.draftFontScale) / 100)}px`;
        setDisabled(
          saveButton,
          state.saving ||
            state.modelSaving ||
            state.hotkeySaving ||
            state.promptSaving ||
            state.loading,
        );
        setText(saveButton, state.saving ? t("shotsSaving") : t("shotsSave"));
        setDisabled(
          captureButton,
          state.capturing || state.modelSaving || statusBusy() || !state.settings,
        );
        setText(
          captureButton,
          state.capturing ? t("shotsCaptureStarting") : t("shotsCapture"),
        );
        setDisabled(retryButton, state.loading);
        setDisabled(
          bubbleSwitch,
          state.saving || state.modelSaving || state.promptSaving || state.loading,
        );
        setDisabled(
          hoverSwitch,
          state.saving || state.modelSaving || state.promptSaving || state.loading,
        );
        setDisabled(
          selectionSwitch,
          state.saving || state.modelSaving || state.promptSaving || state.loading,
        );
        setDisabled(
          fontInput,
          state.saving || state.modelSaving || state.promptSaving || state.loading,
        );
        setDisabled(
          promptInput,
          state.saving || state.modelSaving || state.promptSaving || state.loading,
        );
        setDisabled(
          promptSave,
          state.saving || state.modelSaving || state.promptSaving || state.loading,
        );
        setDisabled(promptReset, state.saving || state.promptSaving || state.loading);
        setText(promptSave, state.promptSaving ? t("shotsPromptSaving") : t("shotsPromptSave"));
        setText(defaultPromptText, state.defaultPrompt || t("shotsPromptDefaultMissing"));
        setText(
          promptCount,
          tf("shotsPromptCounter", { count: String(promptInput.value || "").length }),
        );
        setText(
          promptState,
          state.promptSaving
            ? t("shotsLoading")
            : state.defaultPrompt
              ? t("shotsPromptLoaded")
              : "",
        );
        renderModels();
        renderDictionaries();
        renderRecent();
      }

      function renderStatus() {
        const status = state.status || {};
        const helperState = status.helper && status.helper.state ? String(status.helper.state) : "";
        const ready =
          status.helper?.ready === true || helperState === "ready" || helperState === "active";
        const failed =
          helperState === "error" || helperState === "failed" || helperState === "missing";
        const label = ready
          ? t("shotsReady")
          : failed
            ? t("shotsHelperError")
            : t("shotsStopped");
        const tone = ready ? "ok" : failed ? "err" : "warn";
        setStatusPill(globalStatus, label, tone);
        setStatusPill(statusDetail, label, tone);

        const diagnostic = String(
          status.helper?.error ||
            status.helper?.hotkeyError?.error ||
            status.initError ||
            "",
        ).trim();
        if (diagnostic) setAttr(statusDetail, "title", diagnostic);
        else statusDetail.removeAttribute("title");
        if (ready) {
          setText(
            statusDetail,
            `${t("shotsReady")} · ${String(
              status.helper.hotkey || (state.settings && state.settings.hotkey) || "",
            )}`,
          );
        } else if (diagnostic) {
          setText(statusDetail, `${t("shotsHelperError")} · ${diagnostic.slice(0, 100)}`);
        }

        const failedCapture =
          status.lastCapture &&
          (status.lastCapture.status === "error" || status.lastCapture.status === "cancelled")
            ? String(status.lastCapture.error || "").trim()
            : "";
        const showBusy = statusBusy(status);
        setHidden(busyNote, !(showBusy || failedCapture));
        if (showBusy) {
          setClass(busyNote, "dsh-sst-hint");
          setText(busyNote, t("shotsBusy"));
        } else if (failedCapture) {
          setClass(busyNote, "dsh-sst-hint dsh-sst-err");
          setText(busyNote, tf("shotsLastFailed", { x: failedCapture }));
        } else {
          setClass(busyNote, "dsh-sst-hint");
          setText(busyNote, "");
        }
      }

      function renderAll() {
        if (state.disposed) return;
        renderStatus();
        renderSettings();
      }

      async function refreshRecent() {
        try {
          const payload = await call("/recent", { signal: lifecycle.signal });
          if (state.disposed) return;
          state.recent = Array.isArray(payload.items) ? payload.items : [];
          renderRecent();
        } catch {
          // Status owns the persistent diagnostic for transient history errors.
        }
      }

      async function refreshDictionaries() {
        const payload = await call("/dictionaries", { signal: lifecycle.signal });
        if (state.disposed) return;
        state.dictionaries = Array.isArray(payload.items) ? payload.items : [];
        const maximum = Number(payload.maxArchiveBytes);
        if (Number.isFinite(maximum) && maximum > 0) state.dictionaryMaxBytes = maximum;
        renderDictionaries();
      }

      function dictionaryMimeType(fileName) {
        const extension = String(fileName || "").toLowerCase().split(".").at(-1);
        if (extension === "csv") return "text/csv";
        if (["db", "sqlite", "sqlite3"].includes(extension)) return "application/vnd.sqlite3";
        return "application/zip";
      }

      async function uploadDictionary(file) {
        if (!file || state.dictionaryImporting) return;
        if (Number(file.size) > state.dictionaryMaxBytes) {
          setMessage(
            tf("shotsDictionaryTooLarge", {
              mb: Math.round(state.dictionaryMaxBytes / 1024 / 1024),
            }),
            "err",
          );
          return;
        }
        state.dictionaryImporting = true;
        state.dictionaryImportingName = String(file.name || "dictionary.zip");
        setMessage("");
        renderSettings();
        try {
          const response = await fetch(hostBase() + API_BASE + "/dictionaries", {
            method: "POST",
            cache: "no-store",
            signal: lifecycle.signal,
            headers: {
              "content-type": dictionaryMimeType(file.name),
              "x-dictionary-filename": encodeURIComponent(String(file.name || "dictionary.bin")),
            },
            body: file,
          });
          let payload = null;
          try {
            payload = await response.json();
          } catch {
            // The status code still explains the failure.
          }
          if (!response.ok || !payload || payload.ok !== true) {
            const error = new Error((payload && payload.error) || `HTTP ${response.status}`);
            error.code = payload && payload.code ? String(payload.code) : "";
            throw error;
          }
          await refreshDictionaries();
          if (!state.disposed) {
            setMessage(
              tf("shotsDictionaryImported", {
                name: String(payload.item?.title || file.name || ""),
              }),
              "ok",
            );
          }
        } catch (error) {
          if (!state.disposed) {
            setMessage(tf("shotsDictionaryImportFailed", { x: msgOf(error) }), "err");
          }
        } finally {
          dictionaryFile.value = "";
          if (!state.disposed) {
            state.dictionaryImporting = false;
            state.dictionaryImportingName = "";
            renderSettings();
          }
        }
      }

      async function openDictionaryFolder() {
        if (state.dictionaryOpeningFolder) return;
        state.dictionaryOpeningFolder = true;
        setMessage("");
        renderDictionaries();
        try {
          await call("/dictionaries/open-folder", {
            method: "POST",
            body: {},
            signal: lifecycle.signal,
          });
          if (!state.disposed) setMessage(t("shotsDictionaryFolderOpened"), "ok");
        } catch (error) {
          if (!state.disposed) {
            setMessage(tf("shotsDictionaryFolderFailed", { x: msgOf(error) }), "err");
          }
        } finally {
          if (!state.disposed) {
            state.dictionaryOpeningFolder = false;
            renderDictionaries();
          }
        }
      }

      async function setAllDictionariesEnabled(enabled) {
        if (state.dictionaryUpdatingId || !state.dictionaries.length) return;
        state.dictionaryUpdatingId = "all";
        setMessage("");
        renderDictionaries();
        try {
          await call("/dictionaries", {
            method: "PATCH",
            body: { all: true, enabled: Boolean(enabled) },
            signal: lifecycle.signal,
          });
          await refreshDictionaries();
        } catch (error) {
          if (!state.disposed) {
            setMessage(tf("shotsDictionaryToggleFailed", { x: msgOf(error) }), "err");
          }
        } finally {
          if (!state.disposed) {
            state.dictionaryUpdatingId = "";
            renderDictionaries();
          }
        }
      }

      async function setDictionaryEnabled(item, enabled) {
        if (!item || !item.id || state.dictionaryUpdatingId) return;
        state.dictionaryUpdatingId = String(item.id);
        setMessage("");
        renderDictionaries();
        try {
          await call("/dictionaries", {
            method: "PATCH",
            body: { id: String(item.id), enabled: Boolean(enabled) },
            signal: lifecycle.signal,
          });
          await refreshDictionaries();
        } catch (error) {
          if (!state.disposed) {
            setMessage(tf("shotsDictionaryToggleFailed", { x: msgOf(error) }), "err");
          }
        } finally {
          if (!state.disposed) {
            state.dictionaryUpdatingId = "";
            renderDictionaries();
          }
        }
      }

      async function deleteDictionary(item) {
        if (!item || !item.id || state.dictionaryUpdatingId) return;
        const confirmation = tf("shotsDictionaryDeleteConfirm", {
          name: String(item.title || item.id),
        });
        if (typeof globalThis.confirm === "function" && !globalThis.confirm(confirmation)) return;
        state.dictionaryUpdatingId = String(item.id);
        setMessage("");
        renderDictionaries();
        try {
          await call("/dictionaries", {
            method: "DELETE",
            body: { id: String(item.id) },
            signal: lifecycle.signal,
          });
          await refreshDictionaries();
          if (!state.disposed) setMessage(t("shotsDictionaryDeleted"), "ok");
        } catch (error) {
          if (!state.disposed) {
            setMessage(tf("shotsDictionaryDeleteFailed", { x: msgOf(error) }), "err");
          }
        } finally {
          if (!state.disposed) {
            state.dictionaryUpdatingId = "";
            renderDictionaries();
          }
        }
      }

      async function refreshStatus() {
        if (state.disposed || doc.visibilityState === "hidden") return;
        try {
          const wasBusy = statusBusy();
          const payload = await call("/status", { signal: lifecycle.signal });
          if (state.disposed) return;
          state.status = payload;
          if (payload && payload.settings) {
            state.settings = settingsFrom(payload);
            syncDraftModels();
          }
          renderAll();
          if (wasBusy && !statusBusy(payload)) void refreshRecent();
        } catch (error) {
          if (state.disposed || lifecycle.signal.aborted) return;
          state.status = { helper: { state: "error" } };
          setMessage(tf("shotsResultFailed", { x: msgOf(error) }), "err");
          renderAll();
        }
      }

      async function refreshAll() {
        state.loading = true;
        setMessage("");
        renderAll();
        try {
          const [statusResult, modelsResult, settingsResult, recentResult, dictionariesResult] =
            await Promise.allSettled([
              call("/status", { signal: lifecycle.signal }),
              call("/models", { signal: lifecycle.signal }),
              call("/settings", { signal: lifecycle.signal }),
              call("/recent", { signal: lifecycle.signal }),
              call("/dictionaries", { signal: lifecycle.signal }),
            ]);
          if (state.disposed) return;
          if (statusResult.status === "fulfilled") state.status = statusResult.value;
          if (modelsResult.status === "fulfilled") state.models = modelsResult.value;
          if (settingsResult.status === "fulfilled") {
            state.settings = settingsFrom(settingsResult.value);
            state.defaultPrompt = String(
              settingsResult.value?.prompt?.defaultSystemPrompt || "",
            );
          } else {
            state.settings = settingsFrom(
              statusResult.status === "fulfilled" ? statusResult.value : null,
            );
          }
          state.draftHotkey = state.settings.hotkey;
          syncDraftModels();
          state.draftShowBubble = state.settings.showBubble;
          state.draftHoverLookup = state.settings.hoverLookup;
          state.draftSelectionLookup = state.settings.selectionLookup;
          state.draftFontScale = state.settings.fontScale;
          promptInput.value = state.settings.customInstructions;
          if (recentResult.status === "fulfilled") {
            state.recent = Array.isArray(recentResult.value.items)
              ? recentResult.value.items
              : [];
          }
          if (dictionariesResult.status === "fulfilled") {
            state.dictionaries = Array.isArray(dictionariesResult.value.items)
              ? dictionariesResult.value.items
              : [];
            const maximum = Number(dictionariesResult.value.maxArchiveBytes);
            if (Number.isFinite(maximum) && maximum > 0) state.dictionaryMaxBytes = maximum;
          }
          const rejected = [
            statusResult,
            modelsResult,
            settingsResult,
            recentResult,
            dictionariesResult,
          ].find((result) => result.status === "rejected");
          if (rejected) {
            setMessage(tf("shotsLoadFailed", { x: msgOf(rejected.reason) }), "err");
          }
        } finally {
          if (!state.disposed) {
            state.loading = false;
            renderAll();
          }
        }
      }

      async function applyHotkey() {
        if (state.hotkeySaving || state.saving) return;
        const hotkey = String(state.draftHotkey || "");
        if (!isHotkeyValid(hotkey)) {
          setMessage(t("shotsHotkeyEmpty"), "err");
          return;
        }
        state.hotkeySaving = true;
        setMessage("");
        renderSettings();
        try {
          const payload = await call("/settings", {
            method: "POST",
            body: { hotkey },
            signal: lifecycle.signal,
          });
          if (state.disposed) return;
          state.settings = settingsFrom(payload);
          state.draftHotkey = state.settings.hotkey;
          state.recording = false;
          hotkeyButton.blur();
          setMessage(tf("shotsHotkeyApplied", { hotkey: state.settings.hotkey }), "ok");
          await refreshStatus();
        } catch (error) {
          if (!state.disposed) {
            if (state.settings) state.draftHotkey = state.settings.hotkey;
            setMessage(tf("shotsSaveFailed", { x: msgOf(error) }), "err");
          }
        } finally {
          if (!state.disposed) {
            state.hotkeySaving = false;
            renderSettings();
          }
        }
      }

      async function savePrompt() {
        if (state.promptSaving || state.saving) return;
        state.promptSaving = true;
        setMessage("");
        renderSettings();
        try {
          const customInstructions = String(promptInput.value || "").slice(0, 6000);
          const payload = await call("/settings", {
            method: "POST",
            body: { customInstructions },
            signal: lifecycle.signal,
          });
          if (state.disposed) return;
          state.settings = settingsFrom(payload);
          if (payload?.prompt?.defaultSystemPrompt) {
            state.defaultPrompt = String(payload.prompt.defaultSystemPrompt);
          }
          promptInput.value = state.settings.customInstructions;
          setMessage(t("shotsPromptSaved"), "ok");
        } catch (error) {
          if (!state.disposed) {
            setMessage(tf("shotsSaveFailed", { x: msgOf(error) }), "err");
          }
        } finally {
          if (!state.disposed) {
            state.promptSaving = false;
            renderSettings();
          }
        }
      }

      async function applyModelSelection(kind) {
        if (state.modelSaving || state.saving || state.loading || !state.settings) return;
        const isOcr = kind === "ocr";
        const select = isOcr ? modelSelect : analysisModelSelect;
        const draft = isOcr ? state.draftOcrModel : state.draftAnalysisModel;
        const settingsProvider = isOcr
          ? state.settings.ocrProvider
          : state.settings.analysisProvider;
        const settingsModel = isOcr ? state.settings.ocrModel : state.settings.analysisModel;
        const selected = String(select.value || draft || "");
        const pair = modelPair(selected);
        if (!pair) {
          setMessage(
            t(isOcr ? "shotsModelOcrEmpty" : "shotsModelAnalysisEmpty"),
            "err",
          );
          return;
        }

        if (settingsProvider === pair[0] && settingsModel === pair[1]) {
          if (isOcr) state.draftOcrModel = selected;
          else state.draftAnalysisModel = selected;
          renderSettings();
          return;
        }

        const ocrPair = isOcr
          ? pair
          : [state.settings.ocrProvider, state.settings.ocrModel];
        const analysisPair = isOcr
          ? [state.settings.analysisProvider, state.settings.analysisModel]
          : pair;
        state.modelSaving = kind;
        setMessage(t(isOcr ? "shotsModelApplyingOcr" : "shotsModelApplyingAnalysis"));
        renderSettings();
        try {
          const payload = await call("/settings", {
            method: "POST",
            body: selectionBody(ocrPair, analysisPair),
            signal: lifecycle.signal,
          });
          if (state.disposed) return;
          state.settings = settingsFrom(payload);
          syncDraftModels();
          setMessage(
            tf(isOcr ? "shotsModelAppliedOcr" : "shotsModelAppliedAnalysis", {
              model: pair[1],
            }),
            "ok",
          );
          await refreshStatus();
        } catch (error) {
          if (!state.disposed) {
            syncDraftModels();
            setMessage(tf("shotsModelApplyFailed", { x: msgOf(error) }), "err");
          }
        } finally {
          if (!state.disposed) {
            state.modelSaving = "";
            renderSettings();
          }
        }
      }

      async function saveSettings() {
        if (state.saving) return;
        if (!isHotkeyValid(state.draftHotkey)) {
          setMessage(t("shotsHotkeyEmpty"), "err");
          hotkeyButton.focus();
          return;
        }
        const ocrPair = modelPair(
          selectedModelValue(
            modelSelect,
            state.draftOcrModel,
            state.settings?.ocrProvider,
            state.settings?.ocrModel,
          ),
        );
        if (!ocrPair) {
          setMessage(t("shotsModelOcrEmpty"), "err");
          return;
        }
        const analysisPair = modelPair(
          selectedModelValue(
            analysisModelSelect,
            state.draftAnalysisModel,
            state.settings?.analysisProvider,
            state.settings?.analysisModel,
          ),
        );
        if (!analysisPair) {
          setMessage(t("shotsModelAnalysisEmpty"), "err");
          return;
        }
        state.saving = true;
        setMessage("");
        renderAll();
        try {
          const payload = await call("/settings", {
            method: "POST",
            body: {
              ...selectionBody(ocrPair, analysisPair),
              hotkey: state.draftHotkey,
              showBubble: state.draftShowBubble,
              hoverLookup: state.draftHoverLookup,
              selectionLookup: state.draftSelectionLookup,
              fontScale: state.draftFontScale,
              customInstructions: String(promptInput.value || "").slice(0, 6000),
            },
            signal: lifecycle.signal,
          });
          if (state.disposed) return;
          state.settings = settingsFrom(payload);
          if (payload?.prompt?.defaultSystemPrompt) {
            state.defaultPrompt = String(payload.prompt.defaultSystemPrompt);
          }
          promptInput.value = state.settings.customInstructions;
          state.draftHotkey = state.settings.hotkey;
          syncDraftModels();
          state.draftShowBubble = state.settings.showBubble;
          state.draftHoverLookup = state.settings.hoverLookup;
          state.draftSelectionLookup = state.settings.selectionLookup;
          state.draftFontScale = state.settings.fontScale;
          const warnings = Array.isArray(payload.warnings)
            ? payload.warnings.map((warning) => String(warning)).filter(Boolean)
            : [];
          setMessage(
            warnings.length
              ? `${t("shotsSaved")} · ${warnings.join("; ")}`
              : t("shotsSaved"),
            warnings.length ? "warn" : "ok",
          );
          await refreshStatus();
        } catch (error) {
          if (!state.disposed) {
            if (error && error.code === "HOTKEY_UNAVAILABLE" && state.settings) {
              state.draftHotkey = state.settings.hotkey;
              renderSettings();
            }
            setMessage(tf("shotsSaveFailed", { x: msgOf(error) }), "err");
          }
        } finally {
          if (!state.disposed) {
            state.saving = false;
            renderAll();
          }
        }
      }

      async function captureNow() {
        if (state.capturing || state.saving || state.modelSaving || statusBusy()) return;
        state.capturing = true;
        setMessage("");
        renderAll();
        try {
          const payload = await call("/capture", {
            method: "POST",
            body: {},
            signal: lifecycle.signal,
          });
          if (state.disposed) return;
          setMessage(t("shotsCaptureStarted"), "ok");
          if (payload.status) state.status = payload.status;
          await refreshStatus();
        } catch (error) {
          if (!state.disposed) {
            setMessage(tf("shotsCaptureFailed", { x: msgOf(error) }), "err");
          }
        } finally {
          if (!state.disposed) {
            state.capturing = false;
            renderAll();
          }
        }
      }

      async function openRecent(item) {
        if (state.expandedResultId === item.id) {
          state.recentOpenRequest += 1;
          state.expandedResultId = null;
          state.expandedResult = "";
          renderRecent();
          return;
        }
        const requestId = state.recentOpenRequest + 1;
        state.recentOpenRequest = requestId;
        try {
          const payload = await call("/open", {
            method: "POST",
            body: { id: item.id },
            signal: lifecycle.signal,
          });
          if (state.disposed || requestId !== state.recentOpenRequest) return;
          const record = payload.item || payload;
          state.expandedResultId = item.id;
          state.expandedResult = String(
            record.markdown ||
              record.text ||
              record.error ||
              record.excerpt ||
              t("shotsUnavailable"),
          );
          setText(resultBox, state.expandedResult);
          renderRecent();
          resultBox.scrollIntoView?.({ block: "nearest" });
        } catch (error) {
          if (!state.disposed) {
            setMessage(tf("shotsResultFailed", { x: msgOf(error) }), "err");
          }
        }
      }

      dictionaryImport.addEventListener("click", () => dictionaryFile.click());
      dictionaryOpenFolder.addEventListener("click", () => void openDictionaryFolder());
      dictionaryAllSwitch.addEventListener("click", () => {
        const allEnabled =
          state.dictionaries.length > 0 && state.dictionaries.every((item) => item.enabled);
        void setAllDictionariesEnabled(!allEnabled);
      });
      dictionaryFile.addEventListener("change", () => {
        const file = dictionaryFile.files && dictionaryFile.files[0];
        if (file) void uploadDictionary(file);
      });
      modelSelect.addEventListener("change", () => {
        if (modelSelect.value) state.draftOcrModel = modelSelect.value;
        void applyModelSelection("ocr");
      });
      analysisModelSelect.addEventListener("change", () => {
        if (analysisModelSelect.value) state.draftAnalysisModel = analysisModelSelect.value;
        void applyModelSelection("analysis");
      });
      hotkeyButton.addEventListener("focus", () => {
        state.recording = true;
        renderSettings();
      });
      hotkeyButton.addEventListener("blur", () => {
        state.recording = false;
        if (!isHotkeyValid(state.draftHotkey) && state.settings) {
          state.draftHotkey = state.settings.hotkey;
        }
        renderSettings();
      });
      hotkeyButton.addEventListener(
        "keydown",
        (event) => {
          if (!state.recording) state.recording = true;
          if (event.key === "Escape") {
            event.preventDefault();
            event.stopPropagation();
            if (state.settings) state.draftHotkey = state.settings.hotkey;
            state.recording = false;
            hotkeyButton.blur();
            renderSettings();
            return;
          }
          if (event.key === "Backspace" || event.key === "Delete") {
            if (event.ctrlKey || event.altKey || event.shiftKey || event.metaKey) {
              // Let modifier+Delete continue to the regular shortcut path.
            } else {
              event.preventDefault();
              event.stopPropagation();
              state.draftHotkey = "";
              renderSettings();
              return;
            }
          }
          if (event.key === "Tab" && !event.ctrlKey && !event.altKey && !event.metaKey) {
            state.recording = false;
            return;
          }
          if (["Control", "Alt", "Shift", "Meta"].includes(event.key)) {
            event.preventDefault();
            event.stopPropagation();
            return;
          }
          event.preventDefault();
          event.stopPropagation();
          const next = hotkeyFromEvent(event);
          if (next) {
            state.draftHotkey = next;
            setMessage("");
            renderSettings();
            void applyHotkey();
            return;
          }
          renderSettings();
        },
        true,
      );
      hotkeyApply.addEventListener("click", () => void applyHotkey());
      hotkeyPreset.addEventListener("change", () => {
        if (!hotkeyPreset.value) return;
        state.draftHotkey = hotkeyPreset.value;
        setMessage("");
        renderSettings();
        void applyHotkey();
      });
      promptInput.addEventListener("input", () => {
        setText(
          promptCount,
          tf("shotsPromptCounter", { count: String(promptInput.value || "").length }),
        );
      });
      promptSave.addEventListener("click", () => void savePrompt());
      promptReset.addEventListener("click", () => {
        promptInput.value = "";
        setText(promptCount, tf("shotsPromptCounter", { count: 0 }));
        setMessage("");
        void savePrompt();
      });
      bubbleSwitch.addEventListener("click", () => {
        state.draftShowBubble = !state.draftShowBubble;
        renderSettings();
      });
      hoverSwitch.addEventListener("click", () => {
        state.draftHoverLookup = !state.draftHoverLookup;
        renderSettings();
      });
      selectionSwitch.addEventListener("click", () => {
        state.draftSelectionLookup = !state.draftSelectionLookup;
        renderSettings();
      });
      fontInput.addEventListener("input", () => {
        state.draftFontScale = Math.max(80, Math.min(160, Number(fontInput.value) || 110));
        renderSettings();
      });
      saveButton.addEventListener("click", () => void saveSettings());
      captureButton.addEventListener("click", () => void captureNow());
      retryButton.addEventListener("click", () => void refreshAll());

      state.settings = settingsFrom(null);
      state.draftHotkey = state.settings.hotkey;
      renderAll();
      void refreshAll();
      const statusTimer = globalThis.setInterval(() => void refreshStatus(), 5_000);
      const recentTimer = globalThis.setInterval(() => {
        if (doc.visibilityState !== "hidden") void refreshRecent();
      }, 15_000);

      return () => {
        state.disposed = true;
        lifecycle.abort();
        globalThis.clearInterval(statusTimer);
        globalThis.clearInterval(recentTimer);
        recentDrawer.destroy();
        root.remove();
      };
    }

    function createScreenshotTranslatorSection(locale, t, tf) {
      return class ScreenshotTranslatorSection extends react.Component {
        constructor(props) {
          super(props);
          this.host = null;
          this.cleanup = null;
          this.unsubscribeLocale = null;
          this.state = { revision: 0 };
        }

        mountPage() {
          if (!this.host) return;
          this.cleanup?.();
          this.cleanup = mountScreenshotTranslatorPage(this.host, document, t, tf);
        }

        componentDidMount() {
          this.mountPage();
          this.unsubscribeLocale = locale.subscribe(() => {
            this.setState((previous) => ({ revision: previous.revision + 1 }));
          });
        }

        componentDidUpdate(_previousProps, previousState) {
          if (previousState.revision !== this.state.revision) this.mountPage();
        }

        componentWillUnmount() {
          this.unsubscribeLocale?.();
          this.unsubscribeLocale = null;
          this.cleanup?.();
          this.cleanup = null;
        }

        render() {
          return react.createElement("div", {
            ref: (node) => {
              this.host = node;
            },
          });
        }
      };
    }

    return {
      inject: ["slots", "locale"],
      apply(ctx) {
        ctx.effect(
          () => ctx.locale.register(LOCALE_NS, { zh: DICT.zh, en: DICT.en }),
          "dsh-screenshot-translator: locale",
        );
        const t = ctx.locale.bind(LOCALE_NS);
        const tf = (key, values) =>
          String(t(key)).replace(/\{(\w+)\}/g, (_, name) =>
            values && values[name] !== undefined ? String(values[name]) : "",
          );

        ctx.effect(() => {
          const style = document.createElement("style");
          style.dataset.plugin = "dsh-screenshot-translator";
          style.textContent = CSS;
          document.head.appendChild(style);
          return () => style.remove();
        }, "dsh-screenshot-translator: styles");

        const Section = createScreenshotTranslatorSection(ctx.locale, t, tf);
        ctx.effect(
          () =>
            ctx.slots.inject("settings.section", () =>
              ctx.slots.register(
                {
                  name: "settings.section",
                  id: "screenshot-translator",
                  order: 12,
                  label: () => t("shotsNav"),
                },
                Section,
              ),
            ),
          "dsh-screenshot-translator: settings page",
        );
        ctx.effect(
          () =>
            ctx.slots.inject("settings.section.icon", () =>
              ctx.slots.register(
                {
                  name: "settings.section.icon",
                  id: "screenshot-translator",
                  order: 12,
                  label: () => t("shotsNav"),
                },
                ScreenshotTranslatorIcon,
              ),
            ),
          "dsh-screenshot-translator: settings icon",
        );
      },
    };
  },
});
