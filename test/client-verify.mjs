/**
 * Standalone client-half verification for dsh-screenshot-translator.
 *
 * Run with:
 *   node test/client-verify.mjs
 *
 * This intentionally uses only Node built-ins. The tiny DOM implementation is
 * sufficient for the imperative settings page and keeps this test independent
 * of the control-panel checkout and of profile-specific node_modules paths.
 */

import assert from "node:assert/strict";
import { readFile } from "node:fs/promises";
import vm from "node:vm";

const CLIENT_URL = new URL("../lib/client.js", import.meta.url);
const API_BASE = "/dsh-screenshot-translator";

class FakeEvent {
  constructor(type, init = {}) {
    this.type = type;
    this.bubbles = Boolean(init.bubbles);
    this.key = init.key || "";
    this.code = init.code || "";
    this.ctrlKey = Boolean(init.ctrlKey);
    this.altKey = Boolean(init.altKey);
    this.shiftKey = Boolean(init.shiftKey);
    this.metaKey = Boolean(init.metaKey);
    this.defaultPrevented = false;
    this.cancelBubble = false;
    this.target = null;
    this.currentTarget = null;
  }

  preventDefault() {
    this.defaultPrevented = true;
  }

  stopPropagation() {
    this.cancelBubble = true;
  }

  stopImmediatePropagation() {
    this.cancelBubble = true;
  }
}

class FakeFile {
  constructor(parts, name, options = {}) {
    this.name = name;
    this.type = options.type || "";
    this.size = Array.isArray(parts)
      ? parts.reduce((total, part) => total + String(part).length, 0)
      : Number(parts?.size || 0);
  }
}

function parseSelector(selector) {
  let remaining = String(selector).trim();
  const attributes = [];
  let opening = remaining.indexOf("[");
  while (opening >= 0) {
    const closing = remaining.indexOf("]", opening + 1);
    assert.ok(closing > opening, `unsupported selector: ${selector}`);
    const body = remaining.slice(opening + 1, closing);
    remaining = remaining.slice(0, opening) + remaining.slice(closing + 1);
    const match = /^([^=^]+)(\^?=)?(.*)$/.exec(body);
    assert.ok(match, `unsupported attribute selector: ${selector}`);
    let value = match[3] || "";
    if (
      (value.startsWith('"') && value.endsWith('"')) ||
      (value.startsWith("'") && value.endsWith("'"))
    ) {
      value = value.slice(1, -1);
    }
    attributes.push({ name: match[1], operator: match[2] || "", value });
    opening = remaining.indexOf("[");
  }
  let tag = "";
  let className = "";
  if (remaining.startsWith(".")) className = remaining.slice(1);
  else tag = remaining;
  return { tag: tag.toLowerCase(), className, attributes };
}

function elementMatches(node, selector) {
  const parsed = parseSelector(selector);
  if (parsed.tag && node.tagName.toLowerCase() !== parsed.tag) return false;
  if (parsed.className && !String(node.className || "").split(/\s+/).includes(parsed.className)) {
    return false;
  }
  for (const attribute of parsed.attributes) {
    const value = node.getAttribute(attribute.name);
    if (value === null) return false;
    if (attribute.operator === "=" && value !== attribute.value) return false;
    if (attribute.operator === "^=" && !value.startsWith(attribute.value)) return false;
  }
  return true;
}

class FakeElement {
  constructor(tagName, ownerDocument) {
    this.ownerDocument = ownerDocument;
    this.tagName = String(tagName).toUpperCase();
    this.parentNode = null;
    this.children = [];
    this.className = "";
    this.id = "";
    this.type = "";
    this.value = "";
    this.label = "";
    this.accept = "";
    this.placeholder = "";
    this.maxLength = 0;
    this.rows = 0;
    this.open = false;
    this.selected = false;
    this.hidden = false;
    this.disabled = false;
    this.files = [];
    this.dataset = {};
    this.style = {};
    this.attributes = new Map();
    this._textContent = null;
    this._listeners = new Map();
    this._focused = false;
  }

  get textContent() {
    if (this._textContent !== null) return this._textContent;
    return this.children.map((child) => child.textContent).join("");
  }

  set textContent(value) {
    this._textContent = String(value);
    for (const child of this.children) child.parentNode = null;
    this.children = [];
  }

  get options() {
    const result = [];
    const visit = (node) => {
      for (const child of node.children) {
        if (child.tagName === "OPTION") result.push(child);
        visit(child);
      }
    };
    visit(this);
    return result;
  }

  appendChild(child) {
    assert.ok(child instanceof FakeElement, "appendChild expects a fake element");
    if (child.parentNode) child.remove();
    child.parentNode = this;
    this.children.push(child);
    this._textContent = null;
    return child;
  }

  replaceChildren(...children) {
    for (const child of this.children) child.parentNode = null;
    this.children = [];
    this._textContent = null;
    for (const child of children) this.appendChild(child);
  }

  remove() {
    if (!this.parentNode) return;
    const index = this.parentNode.children.indexOf(this);
    if (index >= 0) this.parentNode.children.splice(index, 1);
    this.parentNode = null;
  }

  setAttribute(name, value) {
    this.attributes.set(String(name), String(value));
  }

  getAttribute(name) {
    return this.attributes.has(String(name)) ? this.attributes.get(String(name)) : null;
  }

  removeAttribute(name) {
    this.attributes.delete(String(name));
  }

  addEventListener(type, listener) {
    if (typeof listener !== "function") return;
    if (!this._listeners.has(type)) this._listeners.set(type, []);
    this._listeners.get(type).push(listener);
  }

  removeEventListener(type, listener) {
    const listeners = this._listeners.get(type);
    if (!listeners) return;
    const filtered = listeners.filter((entry) => entry !== listener);
    if (filtered.length) this._listeners.set(type, filtered);
    else this._listeners.delete(type);
  }

  dispatchEvent(event) {
    const actual = event instanceof FakeEvent ? event : new FakeEvent(String(event));
    actual.target ||= this;
    let current = this;
    while (current) {
      actual.currentTarget = current;
      const listeners = [...(current._listeners.get(actual.type) || [])];
      for (const listener of listeners) {
        listener.call(current, actual);
        if (actual.cancelBubble) break;
      }
      if (actual.cancelBubble || !actual.bubbles) break;
      current = current.parentNode;
    }
    return !actual.defaultPrevented;
  }

  click() {
    if (this.disabled) return;
    this.dispatchEvent(new FakeEvent("click", { bubbles: true }));
  }

  focus() {
    if (this.disabled) return;
    if (this._focused) return;
    this._focused = true;
    this.dispatchEvent(new FakeEvent("focus"));
  }

  blur() {
    if (!this._focused) return;
    this._focused = false;
    this.dispatchEvent(new FakeEvent("blur"));
  }

  scrollIntoView() {}

  querySelectorAll(selector) {
    return this.ownerDocument.queryWithin(this, selector);
  }

  querySelector(selector) {
    return this.querySelectorAll(selector)[0] || null;
  }
}

class FakeDocument {
  constructor() {
    this.visibilityState = "visible";
    this.head = new FakeElement("head", this);
    this.body = new FakeElement("body", this);
  }

  createElement(tagName) {
    return new FakeElement(tagName, this);
  }

  queryWithin(root, selector) {
    const matches = [];
    const visit = (node) => {
      for (const child of node.children) {
        if (elementMatches(child, selector)) matches.push(child);
        visit(child);
      }
    };
    visit(root);
    return matches;
  }

  querySelectorAll(selector) {
    return [
      ...this.queryWithin(this.head, selector),
      ...this.queryWithin(this.body, selector),
    ];
  }

  querySelector(selector) {
    return this.querySelectorAll(selector)[0] || null;
  }

  getElementById(id) {
    return this.querySelectorAll("*").find((node) => node.id === id) || null;
  }
}

async function settle() {
  for (let index = 0; index < 4; index += 1) {
    await new Promise((resolve) => setImmediate(resolve));
  }
}

const document = new FakeDocument();
const host = document.createElement("div");
host.id = "host";
document.body.appendChild(host);

const intervals = new Map();
let nextIntervalId = 1;
let activeLocale = "zh";
let localeDictionaries = null;
const localeListeners = new Set();
const calls = [];
let dictionaries = [
  {
    id: "dict-one",
    title: "Test Dictionary",
    revision: "2026.01",
    kind: "yomitan",
    language: "en",
    termCount: 42,
    enabled: true,
    attribution: "Test data",
  },
];
let settings = {
  hotkey: "Ctrl+Alt+D",
  // Legacy aliases intentionally describe the analysis route in this fixture.
  provider: "provider-one",
  model: "text-one",
  ocrProvider: "provider-one",
  ocrModel: "vision-one",
  analysisProvider: "provider-one",
  analysisModel: "text-one",
  reasoningEffort: "",
  showBubble: true,
  hoverLookup: true,
  selectionLookup: true,
  fontScale: 110,
  customInstructions: "",
};
const recent = [
  {
    id: "recent-one",
    createdAt: "2026-01-01T00:00:00.000Z",
    provider: "provider-one",
    model: "vision-one",
    excerpt: "Example source text",
  },
];

const fetchStub = async (url, init = {}) => {
  const pathname = new URL(String(url)).pathname;
  const method = init.method || "GET";
  calls.push({ pathname, method, headers: init.headers || {}, body: init.body });

  let payload = { ok: true };
  let status = 200;
  if (pathname === `${API_BASE}/status`) {
    payload = {
      ok: true,
      helper: {
        state: "running",
        ready: true,
        hotkey: settings.hotkey,
        captureBusy: false,
      },
      settings,
      lastCapture: null,
    };
  } else if (pathname === `${API_BASE}/models`) {
    payload = {
      ok: true,
      providers: [
        {
          provider: "provider-one",
          providerName: "Provider One",
          models: [
            {
              id: "vision-one",
              name: "Vision One",
              image: true,
              imageCapability: "supported",
            },
            {
              id: "vision-two",
              name: "Vision Two",
              image: true,
              imageCapability: "supported",
            },
            {
              id: "text-one",
              name: "Text One",
              image: false,
              imageCapability: "unsupported",
            },
            {
              id: "text-two",
              name: "Text Two",
              image: false,
              imageCapability: "unsupported",
            },
          ],
        },
      ],
    };
  } else if (pathname === `${API_BASE}/settings`) {
    if (method === "POST") {
      settings = { ...settings, ...JSON.parse(init.body) };
    }
    payload = {
      ok: true,
      settings,
      prompt: {
        defaultSystemPrompt: "Built-in prompt",
        maxCustomInstructions: 6000,
      },
    };
  } else if (pathname === `${API_BASE}/recent`) {
    payload = { ok: true, items: recent };
  } else if (pathname === `${API_BASE}/dictionaries` && method === "GET") {
    payload = {
      ok: true,
      items: dictionaries,
      maxArchiveBytes: 1024 * 1024,
    };
  } else if (pathname === `${API_BASE}/dictionaries` && method === "POST") {
    status = 201;
    const title = String(init.headers["x-dictionary-filename"] || "dictionary.zip");
    dictionaries = [
      ...dictionaries,
      {
        id: "dict-two",
        title,
        kind: "yomitan",
        language: "ja",
        termCount: 100,
        enabled: true,
      },
    ];
    payload = { ok: true, item: dictionaries.at(-1) };
  } else if (pathname === `${API_BASE}/dictionaries` && method === "PATCH") {
    const body = JSON.parse(init.body);
    dictionaries = dictionaries.map((entry) =>
      body.all === true || entry.id === body.id
        ? { ...entry, enabled: body.enabled }
        : entry,
    );
    payload = { ok: true, items: dictionaries };
  } else if (pathname === `${API_BASE}/dictionaries` && method === "DELETE") {
    const body = JSON.parse(init.body);
    dictionaries = dictionaries.filter((entry) => entry.id !== body.id);
    payload = { ok: true, id: body.id };
  } else if (pathname === `${API_BASE}/dictionaries/open-folder`) {
    payload = { ok: true, path: "dictionary-directory" };
  } else if (pathname === `${API_BASE}/capture`) {
    status = 202;
    payload = {
      ok: true,
      state: "requested",
      requestId: "capture-one",
      requestedAt: "2026-01-01T00:00:00.000Z",
    };
  } else if (pathname === `${API_BASE}/open`) {
    payload = {
      ok: true,
      item: {
        id: "recent-one",
        markdown: "# Opened result",
        text: "Opened result",
      },
    };
  } else {
    status = 404;
    payload = { ok: false, error: `Unexpected route: ${pathname}` };
  }

  return {
    ok: status < 400,
    status,
    json: async () => payload,
  };
};

const window = {
  document,
  location: { origin: "http://127.0.0.1:58912" },
  Event: FakeEvent,
  KeyboardEvent: FakeEvent,
  File: FakeFile,
  fetch: fetchStub,
  confirm: () => true,
  __ModuleLoader__: null,
};
window.window = window;

class ReactComponent {
  constructor(props) {
    this.props = props || {};
    this.state = {};
  }

  setState(update, callback) {
    const previous = this.state;
    this.state =
      typeof update === "function" ? update(previous) : { ...previous, ...update };
    this.componentDidUpdate?.(this.props, previous);
    callback?.();
  }
}

const ReactStub = {
  Component: ReactComponent,
  createElement(type, props, ...children) {
    return { type, props, children };
  },
};

const sandbox = {
  window,
  document,
  location: window.location,
  Event: FakeEvent,
  KeyboardEvent: FakeEvent,
  File: FakeFile,
  URL,
  AbortController,
  fetch: fetchStub,
  confirm: window.confirm,
  console,
  setInterval(callback, milliseconds) {
    const id = nextIntervalId++;
    intervals.set(id, { callback, milliseconds });
    return id;
  },
  clearInterval(id) {
    intervals.delete(id);
  },
};
window.__ModuleLoader__ = {
  load(entry) {
    window.__ModuleLoader__.loaded = entry;
  },
};
vm.createContext(sandbox);
vm.runInContext(await readFile(CLIENT_URL, "utf8"), sandbox, {
  filename: CLIENT_URL.pathname,
});

const loaded = window.__ModuleLoader__.loaded;
assert.ok(loaded, "client module did not call window.__ModuleLoader__.load");
assert.equal(loaded.id, "dsh-screenshot-translator");

const module = loaded.factory((id) => {
  assert.equal(id, "react", `unexpected client dependency: ${id}`);
  return ReactStub;
});
assert.deepEqual([...module.inject], ["slots", "locale"]);

const slots = [];
const effectCleanups = [];
const context = {
  effect(callback) {
    const cleanup = callback();
    if (typeof cleanup === "function") effectCleanups.push(cleanup);
    return cleanup;
  },
  slots: {
    inject(_name, callback) {
      return callback();
    },
    register(options, component) {
      const registration = { options, component, disposed: false };
      slots.push(registration);
      return () => {
        registration.disposed = true;
      };
    },
  },
  locale: {
    register(_namespace, dictionariesValue) {
      localeDictionaries = dictionariesValue;
      return () => {
        localeDictionaries = null;
      };
    },
    bind() {
      return (key) => localeDictionaries?.[activeLocale]?.[key] ?? key;
    },
    subscribe(listener) {
      localeListeners.add(listener);
      return () => localeListeners.delete(listener);
    },
  },
};

let page = null;
let pageMounted = false;
try {
  module.apply(context);

  assert.equal(slots.length, 2, "expected exactly two slot registrations");
  assert.deepEqual(
    slots.map((entry) => entry.options.name),
    ["settings.section", "settings.section.icon"],
  );
  for (const entry of slots) {
    assert.equal(entry.options.id, "screenshot-translator");
    assert.equal(entry.options.order, 12);
    assert.equal(entry.options.label(), "截图翻译");
  }
  assert.ok(localeDictionaries?.zh && localeDictionaries?.en);
  assert.deepEqual(
    Object.keys(localeDictionaries.zh).sort(),
    Object.keys(localeDictionaries.en).sort(),
    "Chinese and English locale keys differ",
  );

  const Section = slots[0].component;
  page = new Section({});
  page.host = host;
  page.componentDidMount();
  pageMounted = true;
  await settle();

  const initialText = host.textContent;
  for (const expected of [
    "截图翻译",
    "全局快捷键",
    "模型设置",
    "截图文字识别（OCR）模型",
    "翻译与讲解模型",
    "本地词典",
    "Test Dictionary",
    "提示词与回复风格",
    "悬停查词",
    "划词查词",
    "试一次截图",
    "最近翻译",
  ]) {
    assert.match(initialText, new RegExp(expected), `missing page field: ${expected}`);
  }
  assert.equal(intervals.size, 2, "expected status and recent polling intervals");
  assert.equal(localeListeners.size, 1, "expected one mounted locale subscription");

  for (const suffix of ["/status", "/models", "/settings", "/recent", "/dictionaries"]) {
    assert.ok(
      calls.some((call) => call.method === "GET" && call.pathname === `${API_BASE}${suffix}`),
      `missing GET ${suffix}`,
    );
  }

  const ocrModelSelect = host.querySelector(
    'select[aria-label="截图文字识别（OCR）模型"]',
  );
  const analysisModelSelect = host.querySelector(
    'select[aria-label="翻译与讲解模型"]',
  );
  assert.ok(ocrModelSelect, "OCR model select is missing");
  assert.ok(analysisModelSelect, "analysis model select is missing");

  const ocrOptions = ocrModelSelect.options;
  assert.equal(ocrOptions.length, 2, "OCR selector should contain only image-capable models");
  assert.deepEqual(
    ocrOptions.map((option) => option.value),
    [
      JSON.stringify(["provider-one", "vision-one"]),
      JSON.stringify(["provider-one", "vision-two"]),
    ],
  );
  assert.ok(ocrOptions.every((option) => /支持识图/.test(option.textContent)));
  assert.equal(ocrOptions.some((option) => option.disabled), false);

  const analysisOptions = analysisModelSelect.options;
  assert.equal(analysisOptions.length, 4, "analysis selector should include text-only models");
  const textOnlyOption = analysisOptions.find(
    (option) => option.value === JSON.stringify(["provider-one", "text-two"]),
  );
  assert.ok(textOnlyOption, "text-only analysis model is missing");
  assert.equal(textOnlyOption.disabled, false, "text-only analysis model must be selectable");
  assert.match(textOnlyOption.textContent, /纯文本/);
  assert.match(host.textContent, /当前：Vision One · provider-one \/ vision-one/);
  assert.match(host.textContent, /当前：Text One · provider-one \/ text-one/);

  ocrModelSelect.value = JSON.stringify(["provider-one", "vision-two"]);
  ocrModelSelect.dispatchEvent(new FakeEvent("change", { bubbles: true }));
  await settle();
  assert.ok(
    calls.some((call) => {
      if (call.method !== "POST" || call.pathname !== `${API_BASE}/settings`) return false;
      const body = JSON.parse(call.body);
      return (
        body.ocrProvider === "provider-one" &&
        body.ocrModel === "vision-two" &&
        body.analysisProvider === "provider-one" &&
        body.analysisModel === "text-one" &&
        body.provider === "provider-one" &&
        body.model === "text-one"
      );
    }),
    "changing OCR did not persist both model routes with analysis aliases",
  );
  const restoredVision = ocrModelSelect.options.find(
    (option) => option.value === JSON.stringify(["provider-one", "vision-one"]),
  );
  assert.ok(restoredVision);
  ocrModelSelect.value = restoredVision.value;
  ocrModelSelect.dispatchEvent(new FakeEvent("change", { bubbles: true }));
  await settle();

  analysisModelSelect.value = JSON.stringify(["provider-one", "text-two"]);
  analysisModelSelect.dispatchEvent(new FakeEvent("change", { bubbles: true }));
  await settle();
  assert.ok(
    calls.some((call) => {
      if (call.method !== "POST" || call.pathname !== `${API_BASE}/settings`) return false;
      const body = JSON.parse(call.body);
      return (
        body.ocrProvider === "provider-one" &&
        body.ocrModel === "vision-one" &&
        body.analysisProvider === "provider-one" &&
        body.analysisModel === "text-two" &&
        body.provider === "provider-one" &&
        body.model === "text-two"
      );
    }),
    "changing analysis did not persist independently or preserve OCR",
  );
  const restoredAnalysis = analysisModelSelect.options.find(
    (option) => option.value === JSON.stringify(["provider-one", "text-one"]),
  );
  assert.ok(restoredAnalysis);
  analysisModelSelect.value = restoredAnalysis.value;
  analysisModelSelect.dispatchEvent(new FakeEvent("change", { bubbles: true }));
  await settle();

  const buttonByText = (text, root = host) => {
    const button = root.querySelectorAll("button").find((node) => node.textContent === text);
    assert.ok(button, `button not found: ${text}`);
    assert.equal(button.disabled, false, `button is disabled: ${text}`);
    return button;
  };

  buttonByText("试一次截图").click();
  await settle();
  assert.ok(
    calls.some(
      (call) => call.method === "POST" && call.pathname === `${API_BASE}/capture`,
    ),
    "capture route was not called",
  );

  assert.ok(host.querySelector(".dsh-sst-recent-entry"), "recent translations entry is missing");
  assert.equal(host.textContent.includes("Example source text"), false);
  buttonByText("打开最近翻译").click();
  await settle();
  const recentDrawer = document.body.querySelector(".dsh-sst-recent-drawer");
  assert.ok(recentDrawer, "recent translations drawer is missing");
  assert.equal(recentDrawer.hidden, false, "recent translations drawer did not open");
  assert.match(recentDrawer.textContent, /Example source text/);
  assert.equal(host.textContent.includes("Example source text"), false);
  buttonByText("查看结果", recentDrawer).click();
  await settle();
  assert.match(recentDrawer.textContent, /Opened result/);
  assert.ok(
    calls.some((call) => call.method === "POST" && call.pathname === `${API_BASE}/open`),
    "open route was not called",
  );
  buttonByText("×", recentDrawer).click();
  await settle();
  assert.equal(recentDrawer.hidden, true, "recent translations drawer did not close");
  assert.equal(
    host.querySelector('button[aria-label="打开最近翻译"]')?.getAttribute("aria-expanded"),
    "false",
  );

  const fileInput = host.querySelector(".dsh-sst-file");
  assert.ok(fileInput, "dictionary file input is missing");
  fileInput.files = [new FakeFile(["zip-data"], "sample.zip", { type: "application/zip" })];
  fileInput.dispatchEvent(new FakeEvent("change", { bubbles: true }));
  await settle();
  const upload = calls.find(
    (call) => call.method === "POST" && call.pathname === `${API_BASE}/dictionaries`,
  );
  assert.ok(upload, "dictionary upload route was not called");
  assert.equal(upload.headers["content-type"], "application/zip");
  assert.equal(upload.headers["x-dictionary-filename"], "sample.zip");

  host.querySelector('button[aria-label^="全部词典"]').click();
  await settle();
  host.querySelector('button[aria-label^="Test Dictionary"]').click();
  await settle();
  buttonByText("打开词典目录").click();
  await settle();
  buttonByText("删除").click();
  await settle();
  assert.ok(
    calls.some(
      (call) => call.method === "PATCH" && call.pathname === `${API_BASE}/dictionaries`,
    ),
    "dictionary PATCH route was not called",
  );
  assert.ok(
    calls.some(
      (call) =>
        call.method === "POST" &&
        call.pathname === `${API_BASE}/dictionaries/open-folder`,
    ),
    "dictionary folder route was not called",
  );
  assert.ok(
    calls.some(
      (call) => call.method === "DELETE" && call.pathname === `${API_BASE}/dictionaries`,
    ),
    "dictionary DELETE route was not called",
  );

  const bubbleSwitch = host.querySelector('button[aria-label^="在选区旁显示结果气泡"]');
  const hoverSwitch = host.querySelector('button[aria-label^="悬停查词"]');
  const selectionSwitch = host.querySelector('button[aria-label^="划词查词"]');
  assert.ok(bubbleSwitch && hoverSwitch && selectionSwitch);
  bubbleSwitch.click();
  hoverSwitch.click();
  selectionSwitch.click();

  const fontInput = host.querySelector(".dsh-sst-range");
  fontInput.value = "125";
  fontInput.dispatchEvent(new FakeEvent("input", { bubbles: true }));

  const promptInput = host.querySelector("textarea");
  promptInput.value = "Use concise Chinese.";
  promptInput.dispatchEvent(new FakeEvent("input", { bubbles: true }));
  buttonByText("保存回复风格").click();
  await settle();
  assert.ok(
    calls.some((call) => {
      if (call.method !== "POST" || call.pathname !== `${API_BASE}/settings`) return false;
      return JSON.parse(call.body).customInstructions === "Use concise Chinese.";
    }),
    "prompt save payload was not sent",
  );

  const hotkeyButton = host.querySelector(".dsh-sst-key");
  hotkeyButton.focus();
  hotkeyButton.dispatchEvent(
    new FakeEvent("keydown", {
      key: "K",
      code: "KeyK",
      ctrlKey: true,
      altKey: true,
      bubbles: true,
    }),
  );
  await settle();
  assert.ok(
    calls.some((call) => {
      if (call.method !== "POST" || call.pathname !== `${API_BASE}/settings`) return false;
      return JSON.parse(call.body).hotkey === "Ctrl+Alt+K";
    }),
    "hotkey save payload was not sent",
  );

  buttonByText("保存设置").click();
  await settle();
  const finalSettingsCall = calls
    .filter((call) => call.method === "POST" && call.pathname === `${API_BASE}/settings`)
    .at(-1);
  assert.ok(finalSettingsCall, "settings save route was not called");
  const payload = JSON.parse(finalSettingsCall.body);
  assert.deepEqual(payload, {
    ocrProvider: "provider-one",
    ocrModel: "vision-one",
    analysisProvider: "provider-one",
    analysisModel: "text-one",
    provider: "provider-one",
    model: "text-one",
    reasoningEffort: "",
    hotkey: "Ctrl+Alt+K",
    showBubble: false,
    hoverLookup: false,
    selectionLookup: false,
    fontScale: 125,
    customInstructions: "Use concise Chinese.",
  });

  page.componentWillUnmount();
  pageMounted = false;
  assert.equal(host.children.length, 0, "page DOM was not removed");
  assert.equal(document.body.querySelector(".dsh-sst-recent-drawer"), null, "drawer was not removed");
  assert.equal(intervals.size, 0, "polling intervals were not cleared");
  assert.equal(localeListeners.size, 0, "locale subscription was not removed");

  for (const cleanup of effectCleanups.reverse()) {
    await cleanup();
  }
  assert.equal(
    document.head.querySelector("style[data-plugin='dsh-screenshot-translator']"),
    null,
    "style element was not removed",
  );
  assert.ok(slots.every((entry) => entry.disposed), "slot registrations were not disposed");

  console.log(
    JSON.stringify(
      {
        ok: true,
        moduleId: loaded.id,
        slots: slots.map((entry) => entry.options.name),
        routes: [...new Set(calls.map((call) => `${call.method} ${call.pathname}`))].sort(),
        savedSettings: payload,
        cleanup: {
          page: true,
          intervals: true,
          locale: true,
          drawer: true,
          styles: true,
          slots: true,
        },
      },
      null,
      2,
    ),
  );
} finally {
  if (pageMounted) page?.componentWillUnmount?.();
  for (const cleanup of effectCleanups.reverse()) {
    try {
      await cleanup();
    } catch {
      // Preserve the primary assertion failure.
    }
  }
  for (const id of [...intervals.keys()]) intervals.delete(id);
}
