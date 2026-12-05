import assert from "node:assert/strict";
import { promises as fs } from "node:fs";
import os from "node:os";
import path from "node:path";
import { DatabaseSync } from "node:sqlite";
import { Readable } from "node:stream";
import test from "node:test";

import {
  applyScreenshotTranslator,
  __screenshotTranslatorTest as internals,
} from "../../lib/screenshot-translator.js";

function makeResponse() {
  return {
    statusCode: 0,
    headers: {},
    body: "",
    writableEnded: false,
    writeHead(statusCode, headers = {}) {
      this.statusCode = statusCode;
      this.headers = { ...this.headers, ...headers };
      return this;
    },
    end(body = "") {
      this.body += String(body);
      this.writableEnded = true;
      return this;
    },
  };
}

function makeRequest({ method, body, headers = {} }) {
  const request = Readable.from(
    body === undefined ? [] : [Buffer.from(body, "utf8")],
  );
  request.method = method;
  request.headers = { ...headers };
  return request;
}

const crcTable = Array.from({ length: 256 }, (_, index) => {
  let value = index;
  for (let bit = 0; bit < 8; bit += 1) {
    value = value & 1 ? 0xedb88320 ^ (value >>> 1) : value >>> 1;
  }
  return value >>> 0;
});

function crc32(buffer) {
  let value = 0xffffffff;
  for (const byte of buffer) {
    value = crcTable[(value ^ byte) & 0xff] ^ (value >>> 8);
  }
  return (value ^ 0xffffffff) >>> 0;
}

function createStoredZip(files) {
  const localParts = [];
  const centralParts = [];
  let offset = 0;
  for (const [name, value] of Object.entries(files)) {
    const nameBuffer = Buffer.from(name, "utf8");
    const data = Buffer.isBuffer(value) ? value : Buffer.from(String(value), "utf8");
    const checksum = crc32(data);
    const local = Buffer.alloc(30);
    local.writeUInt32LE(0x04034b50, 0);
    local.writeUInt16LE(20, 4);
    local.writeUInt16LE(0x0800, 6);
    local.writeUInt16LE(0, 8);
    local.writeUInt32LE(checksum, 14);
    local.writeUInt32LE(data.length, 18);
    local.writeUInt32LE(data.length, 22);
    local.writeUInt16LE(nameBuffer.length, 26);
    local.writeUInt16LE(0, 28);
    localParts.push(local, nameBuffer, data);

    const central = Buffer.alloc(46);
    central.writeUInt32LE(0x02014b50, 0);
    central.writeUInt16LE(0x0314, 4);
    central.writeUInt16LE(20, 6);
    central.writeUInt16LE(0x0800, 8);
    central.writeUInt16LE(0, 10);
    central.writeUInt32LE(checksum, 16);
    central.writeUInt32LE(data.length, 20);
    central.writeUInt32LE(data.length, 24);
    central.writeUInt16LE(nameBuffer.length, 28);
    central.writeUInt32LE(offset, 42);
    centralParts.push(central, nameBuffer);
    offset += local.length + nameBuffer.length + data.length;
  }
  const centralSize = centralParts.reduce((sum, part) => sum + part.length, 0);
  const end = Buffer.alloc(22);
  end.writeUInt32LE(0x06054b50, 0);
  end.writeUInt16LE(Object.keys(files).length, 8);
  end.writeUInt16LE(Object.keys(files).length, 10);
  end.writeUInt32LE(centralSize, 12);
  end.writeUInt32LE(offset, 16);
  return Buffer.concat([...localParts, ...centralParts, end]);
}

async function createHarness(options = {}) {
  const root = await fs.mkdtemp(path.join(os.tmpdir(), "dsh-shot-host-"));
  const dataDir = path.join(root, "state");
  const dictionaryDataDir = path.join(root, "plugin-data", "dictionaries");
  const bundledDictionaryDir = path.join(root, "bundled-dictionaries");
  if (options.blockDictionaryDataDir) {
    await fs.mkdir(path.dirname(dictionaryDataDir), { recursive: true });
    await fs.writeFile(dictionaryDataDir, "blocks dictionary initialization", "utf8");
  }
  if (options.bundledDictionaryFiles) {
    await fs.mkdir(bundledDictionaryDir, { recursive: true });
    for (const [name, content] of Object.entries(options.bundledDictionaryFiles)) {
      await fs.writeFile(path.join(bundledDictionaryDir, name), content, "utf8");
    }
  }
  let helperScriptPath = path.join(root, "not-installed", "screenshot-capture.ps1");
  if (options.fakeHelperScript) {
    helperScriptPath = path.join(root, "fake-helper.ps1");
    await fs.writeFile(helperScriptPath, options.fakeHelperScript, "utf8");
  }
  const routes = new Map();
  const disposers = [];
  const savedImages = [];
  const warnings = [];

  const providers = [
    { id: "alpha", name: "Alpha" },
    { id: "beta", name: "Beta" },
    { id: "gamma", name: "Gamma" },
    { id: "broken", name: "Broken provider" },
  ];
  const modelTable = {
    alpha: [
      {
        id: "text-basic",
        name: "Text basic",
        inputModalities: ["text"],
      },
      {
        id: "vision-lite",
        name: "Vision Lite",
        inputModalities: ["text", "image"],
      },
    ],
    beta: [
      {
        id: "vision-pro",
        name: "Vision Pro",
        inputModalities: ["text", "image"],
      },
    ],
    gamma: [
      {
        id: "mystery",
        name: "Capability unknown",
      },
    ],
  };

  const ctx = {
    logger: {
      info() {},
      warn(message) {
        warnings.push(String(message));
      },
    },
    llm: {
      listProviders() {
        return providers;
      },
      async listModels(provider) {
        if (provider === "broken") throw new Error("catalog timeout");
        return modelTable[provider] ?? [];
      },
      async resolveModelInfo(provider, model) {
        const found = (modelTable[provider] ?? []).find((entry) => entry.id === model);
        return {
          provider,
          id: model,
          name: found?.name ?? model,
          ...(found?.inputModalities ? { inputModalities: found.inputModalities } : {}),
        };
      },
      stream(request) {
        if (options.stream) return options.stream(request);
        return (async function* defaultStream() {
          yield { type: "text-delta", index: 0, text: '{"markdown":"unused"}' };
          yield { type: "finish", reason: { kind: "stop" } };
        })();
      },
    },
    attachments: {
      imageLimits: {
        maxImageBytes: 10 * 1024 * 1024,
        maxImagesPerMessage: 1,
        maxMessageImageBytes: 10 * 1024 * 1024,
        maxImagePixels: 20_000_000,
        maxImageDimension: 10_000,
        mediaTypes: ["image/png"],
      },
      async saveImage(input) {
        savedImages.push(input);
        return {
          attachmentId: "attachment-test",
          mediaType: "image/png",
          bytes: input.data.length,
          width: 640,
          height: 480,
          name: input.name,
        };
      },
    },
    agentDefaultModel: {
      currentSelection() {
        return {
          provider: "beta",
          model: "vision-pro",
          reasoningEffort: "high",
        };
      },
    },
    webServer: {
      getOrigin() {
        return "http://127.0.0.1:64173";
      },
      register(route) {
        assert.equal(route.kind, "exact");
        assert.equal(routes.has(route.path), false);
        routes.set(route.path, route.handler);
        return () => routes.delete(route.path);
      },
    },
    get(name) {
      return this[name];
    },
    effect(callback) {
      const cleanup = callback();
      disposers.push(cleanup);
      return cleanup;
    },
  };

  const handle = applyScreenshotTranslator(ctx, {
    dataDir,
    dictionaryDataDir,
    bundledDictionaryDir,
    autoImportDictionaries: options.autoImportDictionaries === true,
    bundledDictionaries: options.bundledDictionaries ?? [],
    helperScriptPath,
    maxBodyBytes: 4_096,
    maxDictionaryBytes: 2 * 1024 * 1024,
    requestTimeoutMs: 5_000,
  });
  await handle.ready;

  async function call(pathname, { method = "GET", body, contentType, headers: extraHeaders } = {}) {
    const handler = routes.get(pathname);
    assert.equal(typeof handler, "function", `route not registered: ${pathname}`);
    const headers = { ...(extraHeaders || {}) };
    if (contentType) headers["content-type"] = contentType;
    if (body !== undefined) {
      headers["content-length"] = String(Buffer.byteLength(body));
    }
    const request = makeRequest({ method, body, headers });
    const response = makeResponse();
    await handler(request, response);
    return {
      status: response.statusCode,
      headers: response.headers,
      body: response.body ? JSON.parse(response.body) : undefined,
    };
  }

  return {
    root,
    dataDir,
    dictionaryDataDir,
    bundledDictionaryDir,
    routes,
    savedImages,
    warnings,
    handle,
    call,
    async close() {
      for (const dispose of disposers.reverse()) {
        if (typeof dispose === "function") await dispose();
      }
      await fs.rm(root, { recursive: true, force: true });
    },
  };
}

test("models aggregate every provider, mark unknown images, and save the image-capable default", async (t) => {
  const harness = await createHarness();
  t.after(() => harness.close());

  const models = await harness.call("/dsh-screenshot-translator/models");
  assert.equal(models.status, 200);
  assert.equal(models.body.ok, true);
  assert.equal(models.body.providers.length, 4);
  assert.deepEqual(
    models.body.providers.map((entry) => entry.provider),
    ["alpha", "beta", "gamma", "broken"],
  );
  assert.equal(models.body.models.length, 4);
  assert.equal(models.body.failures[0].provider, "broken");

  const text = models.body.models.find((entry) => entry.model === "text-basic");
  const vision = models.body.models.find((entry) => entry.model === "vision-pro");
  const alternateVision = models.body.models.find((entry) => entry.model === "vision-lite");
  const unknown = models.body.models.find((entry) => entry.model === "mystery");
  assert.equal(text.image, false);
  assert.equal(text.imageCapability, "unsupported");
  assert.equal(vision.image, true);
  assert.equal(vision.imageCapability, "supported");
  assert.equal(alternateVision.image, true);
  assert.equal(alternateVision.imageCapability, "supported");
  assert.equal(unknown.image, null);
  assert.equal(unknown.imageCapability, "unknown");
  assert.equal(models.body.defaultSelection.provider, "beta");
  assert.equal(models.body.defaultSelection.model, "vision-pro");
  assert.equal(models.body.defaultSelection.reasoningEffort, "");
  assert.equal(models.body.defaultSelection.source, "agent-default");
  assert.equal(models.body.defaultAnalysisSelection.provider, "beta");
  assert.equal(models.body.defaultAnalysisSelection.model, "vision-pro");

  const saved = JSON.parse(
    await fs.readFile(path.join(harness.dataDir, "settings.json"), "utf8"),
  );
  assert.equal(saved.provider, "beta");
  assert.equal(saved.model, "vision-pro");
  assert.equal(saved.reasoningEffort, "");
  assert.equal(harness.savedImages.length, 0);
});

test("settings route validates method, content type, schema, body limit, and writes helper config atomically", async (t) => {
  const harness = await createHarness();
  t.after(() => harness.close());

  const settings = await harness.call("/dsh-screenshot-translator/settings");
  assert.equal(settings.status, 200);
  assert.equal(settings.body.settings.provider, "beta");
  assert.equal(settings.body.settings.model, "vision-pro");
  assert.equal(settings.body.settings.ocrProvider, "beta");
  assert.equal(settings.body.settings.ocrModel, "vision-pro");
  assert.equal(settings.body.settings.analysisProvider, "beta");
  assert.equal(settings.body.settings.analysisModel, "vision-pro");
  assert.equal(settings.body.settings.showBubble, true);
  assert.equal(settings.body.settings.hoverLookup, true);
  assert.equal(settings.body.settings.selectionLookup, true);
  assert.equal(settings.body.settings.fontScale, 110);
  assert.equal(settings.body.settings.hotkey, "Ctrl+Alt+D");
  assert.match(settings.body.prompt.defaultSystemPrompt, /可理解输入/);
  assert.equal(settings.body.prompt.maxCustomInstructions, 6_000);

  const wrongMethod = await harness.call("/dsh-screenshot-translator/settings", {
    method: "PUT",
  });
  assert.equal(wrongMethod.status, 405);
  assert.equal(wrongMethod.body.ok, false);

  const wrongType = await harness.call("/dsh-screenshot-translator/settings", {
    method: "POST",
    body: "{}",
    contentType: "text/plain",
  });
  assert.equal(wrongType.status, 415);
  assert.equal(wrongType.body.code, "UNSUPPORTED_CONTENT_TYPE");

  const invalidSchema = await harness.call("/dsh-screenshot-translator/settings", {
    method: "POST",
    body: JSON.stringify({ hotkey: 42 }),
    contentType: "application/json; charset=utf-8",
  });
  assert.equal(invalidSchema.status, 400);
  assert.equal(invalidSchema.body.code, "INVALID_HOTKEY");

  const invalidHotkey = await harness.call("/dsh-screenshot-translator/settings", {
    method: "POST",
    body: JSON.stringify({ hotkey: "Alt" }),
    contentType: "application/json",
  });
  assert.equal(invalidHotkey.status, 400);
  assert.equal(invalidHotkey.body.code, "INVALID_HOTKEY");

  const invalidPrompt = await harness.call("/dsh-screenshot-translator/settings", {
    method: "POST",
    body: JSON.stringify({ customInstructions: 42 }),
    contentType: "application/json",
  });
  assert.equal(invalidPrompt.status, 400);
  assert.equal(invalidPrompt.body.code, "INVALID_CUSTOM_INSTRUCTIONS");

  const invalidFont = await harness.call("/dsh-screenshot-translator/settings", {
    method: "POST",
    body: JSON.stringify({ fontScale: 200 }),
    contentType: "application/json",
  });
  assert.equal(invalidFont.status, 400);
  assert.equal(invalidFont.body.code, "INVALID_FONT_SCALE");

  const textOnlyOcr = await harness.call("/dsh-screenshot-translator/settings", {
    method: "POST",
    body: JSON.stringify({
      ocrProvider: "alpha",
      ocrModel: "text-basic",
    }),
    contentType: "application/json",
  });
  assert.equal(textOnlyOcr.status, 400);
  assert.equal(textOnlyOcr.body.code, "MODEL_DOES_NOT_SUPPORT_IMAGES");

  const incompleteOcr = await harness.call("/dsh-screenshot-translator/settings", {
    method: "POST",
    body: JSON.stringify({ ocrProvider: "alpha" }),
    contentType: "application/json",
  });
  assert.equal(incompleteOcr.status, 400);
  assert.equal(incompleteOcr.body.code, "INCOMPLETE_MODEL_SELECTION");

  const legacyAnalysisAlias = await harness.call("/dsh-screenshot-translator/settings", {
    method: "POST",
    body: JSON.stringify({ provider: "alpha", model: "text-basic" }),
    contentType: "application/json",
  });
  assert.equal(legacyAnalysisAlias.status, 200, JSON.stringify(legacyAnalysisAlias.body));
  assert.equal(legacyAnalysisAlias.body.settings.provider, "alpha");
  assert.equal(legacyAnalysisAlias.body.settings.model, "text-basic");
  assert.equal(legacyAnalysisAlias.body.settings.analysisProvider, "alpha");
  assert.equal(legacyAnalysisAlias.body.settings.analysisModel, "text-basic");
  assert.equal(legacyAnalysisAlias.body.settings.ocrProvider, "beta");
  assert.equal(legacyAnalysisAlias.body.settings.ocrModel, "vision-pro");

  const oversized = makeRequest({
    method: "POST",
    body: "{}",
    headers: {
      "content-type": "application/json",
      "content-length": "5000",
    },
  });
  const oversizedResponse = makeResponse();
  await harness.routes.get("/dsh-screenshot-translator/settings")(oversized, oversizedResponse);
  assert.equal(oversizedResponse.statusCode, 413);
  assert.equal(JSON.parse(oversizedResponse.body).code, "BODY_TOO_LARGE");

  const valid = await harness.call("/dsh-screenshot-translator/settings", {
    method: "POST",
    body: JSON.stringify({
      hotkey: "Ctrl+Alt+Shift+Semicolon",
      ocrProvider: "alpha",
      ocrModel: "vision-lite",
      analysisProvider: "alpha",
      analysisModel: "text-basic",
      reasoningEffort: "medium",
      showBubble: false,
      hoverLookup: false,
      selectionLookup: true,
      fontScale: 125,
      customInstructions: "先用一句白话概括，再给出 B1 难度的英文改写。",
    }),
    contentType: "application/json",
  });
  assert.equal(valid.status, 200);
  assert.equal(valid.body.ok, true);
  assert.equal(valid.body.settings.hotkey, "Ctrl+Alt+Shift+Semicolon");
  assert.equal(valid.body.settings.ocrProvider, "alpha");
  assert.equal(valid.body.settings.ocrModel, "vision-lite");
  assert.equal(valid.body.settings.analysisProvider, "alpha");
  assert.equal(valid.body.settings.analysisModel, "text-basic");
  assert.equal(valid.body.settings.provider, "alpha");
  assert.equal(valid.body.settings.model, "text-basic");
  assert.equal(valid.body.settings.showBubble, false);
  assert.equal(valid.body.settings.hoverLookup, false);
  assert.equal(valid.body.settings.selectionLookup, true);
  assert.equal(valid.body.settings.fontScale, 125);
  assert.equal(
    valid.body.settings.customInstructions,
    "先用一句白话概括，再给出 B1 难度的英文改写。",
  );
  assert.ok(
    valid.body.warnings.some((warning) => /截图助手目前无法运行/.test(warning)),
    JSON.stringify(valid.body.warnings),
  );

  const savedSettings = JSON.parse(
    await fs.readFile(path.join(harness.dataDir, "settings.json"), "utf8"),
  );
  assert.equal(
    savedSettings.customInstructions,
    "先用一句白话概括，再给出 B1 难度的英文改写。",
  );
  assert.equal(savedSettings.hoverLookup, false);
  assert.equal(savedSettings.selectionLookup, true);
  assert.equal(savedSettings.fontScale, 125);
  assert.equal(savedSettings.ocrProvider, "alpha");
  assert.equal(savedSettings.ocrModel, "vision-lite");
  assert.equal(savedSettings.analysisProvider, "alpha");
  assert.equal(savedSettings.analysisModel, "text-basic");
  assert.equal(savedSettings.provider, "alpha");
  assert.equal(savedSettings.model, "text-basic");
  const helperConfig = JSON.parse(
    await fs.readFile(path.join(harness.dataDir, "helper-config.json"), "utf8"),
  );
  assert.deepEqual(helperConfig, {
    version: 1,
    hotkey: "Ctrl+Alt+Shift+Semicolon",
    showBubble: false,
    hoverLookup: false,
    selectionLookup: true,
    fontScale: 125,
  });
  const names = await fs.readdir(harness.dataDir);
  assert.equal(names.some((name) => name.endsWith(".tmp")), false);
});

test("bundled dictionaries auto-import into the user dictionary index on first initialization", async (t) => {
  const csv = [
    "id,word,sw,phonetic,definition,translation,pos,collins,oxford,tag,bnc,frq,exchange,detail,audio",
    "1,bundled,bundled,ˈbʌndəld,\"provided as part of a package\",\"随附的；内置的\",n:100,5,1,cet4,1000,900,,,",
  ].join("\n");
  const harness = await createHarness({
    autoImportDictionaries: true,
    bundledDictionaries: ["ecdict.csv"],
    bundledDictionaryFiles: { "ecdict.csv": csv },
  });
  t.after(() => harness.close());

  const dictionaries = await harness.call("/dsh-screenshot-translator/dictionaries");
  assert.equal(dictionaries.status, 200);
  assert.equal(dictionaries.body.items.length, 1);
  assert.equal(dictionaries.body.items[0].title, "ECDICT");
  assert.equal(dictionaries.body.items[0].kind, "ecdict-csv");
  assert.equal(dictionaries.body.items[0].termCount, 1);

  const marker = JSON.parse(
    await fs.readFile(
      path.join(harness.dictionaryDataDir, "bundled-dictionaries.imported.json"),
      "utf8",
    ),
  );
  assert.equal(marker.version, 1);
  assert.match(marker.dictionaries["ecdict.csv"].sha256, /^[a-f0-9]{64}$/);
  assert.ok(
    harness.warnings.some((warning) => warning.startsWith("dsh-screenshot-translator:")),
    JSON.stringify(harness.warnings),
  );

  const removed = await harness.call("/dsh-screenshot-translator/dictionaries", {
    method: "DELETE",
    body: JSON.stringify({ id: dictionaries.body.items[0].id }),
    contentType: "application/json",
  });
  assert.equal(removed.status, 200, JSON.stringify(removed.body));
  await fs.writeFile(
    path.join(harness.bundledDictionaryDir, "ecdict.csv"),
    `${csv}\n2,bundled-update,bundled-update,,updated,,n:100,,,,,,,`,
    "utf8",
  );
  const tombstone = JSON.parse(
    await fs.readFile(
      path.join(harness.dictionaryDataDir, "bundled-dictionaries.imported.json"),
      "utf8",
    ),
  );
  assert.equal(tombstone.dictionaries["ecdict.csv"].deletedByUser, true);
});

test("Yomitan dictionaries import, persist their ZIP in the plugin data directory, toggle, and delete", async (t) => {
  const harness = await createHarness();
  t.after(() => harness.close());

  assert.equal(
    typeof harness.routes.get("/dsh-screenshot-translator/dictionaries/open-folder"),
    "function",
  );
  const initial = await harness.call("/dsh-screenshot-translator/dictionaries");
  assert.equal(initial.status, 200);
  assert.deepEqual(initial.body.items, []);
  assert.equal(initial.body.maxArchiveBytes, 2 * 1024 * 1024);

  const archive = createStoredZip({
    "index.json": JSON.stringify({
      title: "小学館 日中・日中辞典",
      revision: "test-1",
      format: 3,
      attribution: "测试词库",
      sourceLanguage: "ja",
      targetLanguage: "zh",
    }),
    "tag_bank_1.json": JSON.stringify([
      ["n", "partOfSpeech", 0, "noun", 0],
      ["v5r", "partOfSpeech", 1, "Godan verb", 0],
    ]),
    "term_bank_1.json": JSON.stringify([
      ["目", "め", "n", "", 100, ["眼睛"], 1, ""],
      ["瞑る", "つむる", "v5r", "v5r", 80, ["闭上眼睛", "合上"], 2, ""],
    ]),
  });
  const imported = await harness.call("/dsh-screenshot-translator/dictionaries", {
    method: "POST",
    body: archive,
    contentType: "application/zip",
    headers: {
      "x-dictionary-filename": encodeURIComponent("shogakukan.zip"),
    },
  });
  assert.equal(imported.status, 201, JSON.stringify(imported.body));
  assert.equal(imported.body.item.title, "小学館 日中・日中辞典");
  assert.equal(imported.body.item.termCount, 2);
  assert.equal(imported.body.item.language, "ja");
  assert.equal(imported.body.item.enabled, true);
  assert.match(imported.body.item.archiveFile, /^[a-f0-9]{24}\.zip$/);
  const storedArchive = path.join(
    harness.dictionaryDataDir,
    imported.body.item.archiveFile,
  );
  assert.equal((await fs.stat(storedArchive)).isFile(), true);

  const listed = await harness.call("/dsh-screenshot-translator/dictionaries");
  assert.equal(listed.status, 200);
  assert.equal(listed.body.items.length, 1);

  const disabled = await harness.call("/dsh-screenshot-translator/dictionaries", {
    method: "PATCH",
    body: JSON.stringify({ id: imported.body.item.id, enabled: false }),
    contentType: "application/json",
  });
  assert.equal(disabled.status, 200);
  assert.equal(disabled.body.item.enabled, false);

  const enabledAll = await harness.call("/dsh-screenshot-translator/dictionaries", {
    method: "PATCH",
    body: JSON.stringify({ all: true, enabled: true }),
    contentType: "application/json",
  });
  assert.equal(enabledAll.status, 200);
  assert.equal(enabledAll.body.items[0].enabled, true);

  const deleted = await harness.call("/dsh-screenshot-translator/dictionaries", {
    method: "DELETE",
    body: JSON.stringify({ id: imported.body.item.id }),
    contentType: "application/json",
  });
  assert.equal(deleted.status, 200);
  await assert.rejects(fs.stat(storedArchive), (error) => error.code === "ENOENT");
  const emptyAgain = await harness.call("/dsh-screenshot-translator/dictionaries");
  assert.deepEqual(emptyAgain.body.items, []);
});

test("result-window lookup and model switches are persisted by the host", async (t) => {
  const fakeHelperScript = String.raw`
param([string]$StateDir, [string]$Hotkey = 'Ctrl+Alt+Shift+F25')
[Console]::Out.WriteLine('{"type":"ready","hotkey":"Ctrl+Alt+Shift+F25"}')
[Console]::Out.WriteLine('{"type":"lookup-settings","hoverLookup":false,"selectionLookup":true,"fontScale":125}')
[Console]::Out.WriteLine('{"type":"model-settings","provider":"alpha","model":"vision-lite","name":"Vision Lite"}')
while ($true) {
  Start-Sleep -Milliseconds 100
  $control = Join-Path $StateDir 'helper-control.json'
  if (Test-Path $control) {
    try {
      $command = Get-Content -Raw $control | ConvertFrom-Json
      Remove-Item -LiteralPath $control -Force
      if ($command.action -eq 'exit') { [Console]::Out.WriteLine('{"type":"exit"}'); exit 0 }
    } catch {}
  }
}
`;
  const harness = await createHarness({ fakeHelperScript });
  t.after(() => harness.close());

  const settingsPath = path.join(harness.dataDir, "settings.json");
  let saved = null;
  const deadline = Date.now() + 4_000;
  while (Date.now() < deadline) {
    saved = await fs.readFile(settingsPath, "utf8").then(JSON.parse).catch(() => null);
    if (
      saved?.hoverLookup === false &&
      saved?.fontScale === 125 &&
      saved?.provider === "alpha" &&
      saved?.model === "vision-lite"
    ) {
      break;
    }
    await new Promise((resolve) => setTimeout(resolve, 50));
  }
  assert.equal(saved.hoverLookup, false);
  assert.equal(saved.selectionLookup, true);
  assert.equal(saved.fontScale, 125);
  assert.equal(saved.provider, "alpha");
  assert.equal(saved.model, "vision-lite");
  assert.equal(saved.analysisProvider, "alpha");
  assert.equal(saved.analysisModel, "vision-lite");
  assert.equal(saved.ocrProvider, "beta");
  assert.equal(saved.ocrModel, "vision-pro");
  const status = await harness.call("/dsh-screenshot-translator/status");
  assert.equal(status.body.settings.hoverLookup, false);
  assert.equal(status.body.settings.selectionLookup, true);
  assert.equal(status.body.settings.fontScale, 125);
  assert.equal(status.body.settings.provider, "alpha");
  assert.equal(status.body.settings.model, "vision-lite");
  assert.equal(status.body.settings.analysisProvider, "alpha");
  assert.equal(status.body.settings.analysisModel, "vision-lite");
});

test("live model events rerun only the affected stages without another screenshot", async (t) => {
  const fakeHelperScript = String.raw`
param([string]$StateDir, [string]$Hotkey = 'Ctrl+Alt+Shift+F23')
$png = [Convert]::FromBase64String('iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII=')
$capturePath = Join-Path $StateDir 'capture-rerun-test-0001.png'
[IO.File]::WriteAllBytes($capturePath, $png)
[Console]::Out.WriteLine((@{ type='ready'; hotkey='Ctrl+Alt+Shift+F23' } | ConvertTo-Json -Compress))
[Console]::Out.WriteLine((@{ type='model-settings'; ocrProvider='alpha'; ocrModel='vision-lite'; analysisProvider='alpha'; analysisModel='text-basic' } | ConvertTo-Json -Compress))
Start-Sleep -Milliseconds 350
[Console]::Out.WriteLine((@{ type='capture'; id='rerun-test-0001'; path=$capturePath; width=1; height=1 } | ConvertTo-Json -Compress))
Start-Sleep -Milliseconds 1300
[Console]::Out.WriteLine((@{ type='model-settings'; id='rerun-test-0001'; analysisProvider='beta'; analysisModel='vision-pro' } | ConvertTo-Json -Compress))
Start-Sleep -Milliseconds 1300
[Console]::Out.WriteLine((@{ type='model-settings'; id='rerun-test-0001'; ocrProvider='beta'; ocrModel='vision-pro' } | ConvertTo-Json -Compress))
while ($true) {
  Start-Sleep -Milliseconds 100
  $control = Join-Path $StateDir 'helper-control.json'
  if (Test-Path $control) {
    try {
      $command = Get-Content -Raw $control | ConvertFrom-Json
      Remove-Item -LiteralPath $control -Force
      if ($command.action -eq 'exit') {
        [Console]::Out.WriteLine('{"type":"exit"}')
        exit 0
      }
    } catch {}
  }
}
`;
  const calls = [];
  const harness = await createHarness({
    fakeHelperScript,
    stream(request) {
      const system = String(request.system || "");
      const stage = system.includes("截图文字识别器")
        ? "ocr"
        : system.includes("多语种翻译")
          ? "translation"
          : system.includes("多语种阅读理解教练")
            ? "meaning"
            : "unknown";
      calls.push({ stage, provider: request.provider, model: request.model });
      return (async function* modelStream() {
        if (stage === "ocr") {
          yield {
            type: "text-delta",
            index: 0,
            text: JSON.stringify({
              sourceLanguage: "en",
              sourceType: "sentence",
              recognizedText: "The swift fox.",
            }),
          };
        } else if (stage === "translation") {
          yield {
            type: "text-delta",
            index: 0,
            text: JSON.stringify({ translationZh: "敏捷的狐狸。" }),
          };
        } else if (stage === "meaning") {
          yield {
            type: "text-delta",
            index: 0,
            text: JSON.stringify({ explanation: "这是在描写一只敏捷的狐狸。" }),
          };
        } else {
          throw new Error("unknown model stage");
        }
        yield { type: "finish", reason: { kind: "stop" } };
      })();
    },
  });
  t.after(() => harness.close());

  const resultPath = path.join(harness.dataDir, "result-rerun-test-0001.json");
  const deadline = Date.now() + 7_000;
  let result = null;
  while (Date.now() < deadline) {
    result = await fs.readFile(resultPath, "utf8").then(JSON.parse).catch(() => null);
    if (
      result?.partial === false
      && result?.revision >= 3
      && result?.ocrModel === "vision-pro"
      && result?.analysisModel === "vision-pro"
    ) break;
    await new Promise((resolve) => setTimeout(resolve, 50));
  }
  assert.equal(result?.partial, false, JSON.stringify(result));
  assert.equal(result.revision, 3);
  assert.equal(result.ocrProvider, "beta");
  assert.equal(result.ocrModel, "vision-pro");
  assert.equal(result.analysisProvider, "beta");
  assert.equal(result.analysisModel, "vision-pro");
  assert.equal(result.wordLookup.state, "deferred");
  assert.deepEqual(result.structured.words, []);
  assert.equal(harness.savedImages.length, 1);

  const ocrCalls = calls.filter((entry) => entry.stage === "ocr");
  const analysisCalls = calls.filter((entry) => entry.stage !== "ocr");
  assert.deepEqual(
    ocrCalls.map((entry) => `${entry.provider}/${entry.model}`),
    ["alpha/vision-lite", "beta/vision-pro"],
  );
  assert.equal(analysisCalls.length, 6, JSON.stringify(calls));
  assert.deepEqual(
    analysisCalls.slice(0, 2).map((entry) => `${entry.provider}/${entry.model}`),
    ["alpha/text-basic", "alpha/text-basic"],
  );
  assert.deepEqual(
    analysisCalls.slice(2, 4).map((entry) => `${entry.provider}/${entry.model}`),
    ["beta/vision-pro", "beta/vision-pro"],
  );
  assert.deepEqual(
    analysisCalls.slice(4).map((entry) => `${entry.provider}/${entry.model}`),
    ["beta/vision-pro", "beta/vision-pro"],
  );
});

test("a failed live rerun writes a terminal error payload for the result window", async (t) => {
  const fakeHelperScript = String.raw`
param([string]$StateDir, [string]$Hotkey = 'Ctrl+Alt+Shift+F21')
$png = [Convert]::FromBase64String('iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII=')
$capturePath = Join-Path $StateDir 'capture-rerun-error-0001.png'
[IO.File]::WriteAllBytes($capturePath, $png)
[Console]::Out.WriteLine((@{ type='ready'; hotkey='Ctrl+Alt+Shift+F21' } | ConvertTo-Json -Compress))
[Console]::Out.WriteLine((@{ type='model-settings'; ocrProvider='alpha'; ocrModel='vision-lite'; analysisProvider='alpha'; analysisModel='text-basic' } | ConvertTo-Json -Compress))
Start-Sleep -Milliseconds 250
[Console]::Out.WriteLine((@{ type='capture'; id='rerun-error-0001'; path=$capturePath; width=1; height=1 } | ConvertTo-Json -Compress))
Start-Sleep -Milliseconds 900
[Console]::Out.WriteLine((@{ type='model-settings'; id='rerun-error-0001'; analysisProvider='beta'; analysisModel='vision-pro' } | ConvertTo-Json -Compress))
while ($true) {
  Start-Sleep -Milliseconds 100
  $control = Join-Path $StateDir 'helper-control.json'
  if (Test-Path $control) {
    try {
      $command = Get-Content -Raw $control | ConvertFrom-Json
      Remove-Item -LiteralPath $control -Force
      if ($command.action -eq 'exit') {
        [Console]::Out.WriteLine('{"type":"exit"}')
        exit 0
      }
    } catch {}
  }
}
`;
  const harness = await createHarness({
    fakeHelperScript,
    stream(request) {
      const system = String(request.system || "");
      return (async function* modelStream() {
        if (system.includes("截图文字识别器")) {
          yield {
            type: "text-delta",
            index: 0,
            text: JSON.stringify({
              sourceLanguage: "en",
              sourceType: "sentence",
              recognizedText: "The retry target.",
            }),
          };
          yield { type: "finish", reason: { kind: "stop" } };
          return;
        }
        if (request.provider === "beta") {
          yield {
            type: "finish",
            reason: {
              kind: "aborted",
              failure: { message: "rerun aborted upstream", code: "MODEL_ABORTED" },
            },
          };
          return;
        }
        if (system.includes("多语种翻译")) {
          yield {
            type: "text-delta",
            index: 0,
            text: JSON.stringify({ translationZh: "重试目标。" }),
          };
        } else {
          yield {
            type: "text-delta",
            index: 0,
            text: JSON.stringify({ explanation: "这是重试的初始结果。" }),
          };
        }
        yield { type: "finish", reason: { kind: "stop" } };
      })();
    },
  });
  t.after(() => harness.close());

  const resultPath = path.join(harness.dataDir, "result-rerun-error-0001.json");
  const deadline = Date.now() + 5_000;
  let result = null;
  while (Date.now() < deadline) {
    result = await fs.readFile(resultPath, "utf8").then(JSON.parse).catch(() => null);
    if (result?.terminal === true) break;
    await new Promise((resolve) => setTimeout(resolve, 50));
  }
  assert.equal(result?.ok, false, JSON.stringify(result));
  assert.equal(result.terminal, true);
  assert.equal(result.partial, false);
  assert.equal(result.phase, "error");
  assert.equal(result.status, "error");
  assert.equal(result.revision, 2);
  assert.equal(result.rerun, true);
  assert.equal(result.aborted, true);
  assert.equal(result.analysisProvider, "beta");
  assert.equal(result.analysisModel, "vision-pro");
  assert.equal(result.code, "MODEL_ABORTED");
  assert.match(result.error, /rerun aborted upstream/);
});

test("result-window-closed invalidates the live capture and aborts its rerun", async (t) => {
  const fakeHelperScript = String.raw`
param([string]$StateDir, [string]$Hotkey = 'Ctrl+Alt+Shift+F20')
$png = [Convert]::FromBase64String('iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII=')
$capturePath = Join-Path $StateDir 'capture-window-close-0001.png'
[IO.File]::WriteAllBytes($capturePath, $png)
[Console]::Out.WriteLine((@{ type='ready'; hotkey='Ctrl+Alt+Shift+F20' } | ConvertTo-Json -Compress))
[Console]::Out.WriteLine((@{ type='model-settings'; ocrProvider='alpha'; ocrModel='vision-lite'; analysisProvider='alpha'; analysisModel='text-basic' } | ConvertTo-Json -Compress))
Start-Sleep -Milliseconds 250
[Console]::Out.WriteLine((@{ type='capture'; id='window-close-0001'; path=$capturePath; width=1; height=1 } | ConvertTo-Json -Compress))
Start-Sleep -Milliseconds 650
[Console]::Out.WriteLine((@{ type='model-settings'; id='window-close-0001'; analysisProvider='beta'; analysisModel='vision-pro' } | ConvertTo-Json -Compress))
Start-Sleep -Milliseconds 500
[Console]::Out.WriteLine((@{ type='result-window-closed'; id='window-close-0001' } | ConvertTo-Json -Compress))
Start-Sleep -Milliseconds 400
[Console]::Out.WriteLine((@{ type='model-settings'; id='window-close-0001'; analysisProvider='alpha'; analysisModel='text-basic' } | ConvertTo-Json -Compress))
while ($true) {
  Start-Sleep -Milliseconds 100
  $control = Join-Path $StateDir 'helper-control.json'
  if (Test-Path $control) {
    try {
      $command = Get-Content -Raw $control | ConvertFrom-Json
      Remove-Item -LiteralPath $control -Force
      if ($command.action -eq 'exit') {
        [Console]::Out.WriteLine('{"type":"exit"}')
        exit 0
      }
    } catch {}
  }
}
`;
  const calls = [];
  let abortedStreams = 0;
  const harness = await createHarness({
    fakeHelperScript,
    stream(request) {
      const system = String(request.system || "");
      calls.push({ system, provider: request.provider, model: request.model });
      return (async function* modelStream() {
        if (system.includes("截图文字识别器")) {
          yield {
            type: "text-delta",
            index: 0,
            text: JSON.stringify({
              sourceLanguage: "en",
              sourceType: "sentence",
              recognizedText: "The close target.",
            }),
          };
          yield { type: "finish", reason: { kind: "stop" } };
          return;
        }
        if (request.provider === "beta") {
          await new Promise((resolve) => {
            if (request.signal.aborted) {
              abortedStreams += 1;
              resolve();
              return;
            }
            request.signal.addEventListener("abort", () => {
              abortedStreams += 1;
              resolve();
            }, { once: true });
          });
          throw new Error("rerun cancelled");
        }
        if (system.includes("多语种翻译")) {
          yield {
            type: "text-delta",
            index: 0,
            text: JSON.stringify({ translationZh: "关闭目标。" }),
          };
        } else {
          yield {
            type: "text-delta",
            index: 0,
            text: JSON.stringify({ explanation: "这是初始分析。" }),
          };
        }
        yield { type: "finish", reason: { kind: "stop" } };
      })();
    },
  });
  t.after(() => harness.close());

  await new Promise((resolve) => setTimeout(resolve, 2_000));
  assert.equal(abortedStreams, 2);
  assert.equal(calls.length, 5, JSON.stringify(calls));
  assert.equal(calls.slice(0, 3).every((entry) => entry.provider === "alpha"), true);
  assert.equal(calls.slice(3).every((entry) => entry.provider === "beta"), true);
  const result = JSON.parse(
    await fs.readFile(path.join(harness.dataDir, "result-window-close-0001.json"), "utf8"),
  );
  assert.equal(result.ok, true);
  assert.equal(result.phase, "complete");
  assert.equal(result.revision, 1);
  assert.equal(result.terminal, undefined);
});

test("a startup close prevents the capture from registering or accepting reruns", async (t) => {
  const fakeHelperScript = String.raw`
param([string]$StateDir, [string]$Hotkey = 'Ctrl+Alt+Shift+F19')
$png = [Convert]::FromBase64String('iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII=')
$capturePath = Join-Path $StateDir 'capture-startup-close-0001.png'
[IO.File]::WriteAllBytes($capturePath, $png)
[Console]::Out.WriteLine((@{ type='ready'; hotkey='Ctrl+Alt+Shift+F19' } | ConvertTo-Json -Compress))
[Console]::Out.WriteLine((@{ type='model-settings'; ocrProvider='alpha'; ocrModel='vision-lite'; analysisProvider='alpha'; analysisModel='text-basic' } | ConvertTo-Json -Compress))
Start-Sleep -Milliseconds 250
[Console]::Out.WriteLine((@{ type='capture'; id='startup-close-0001'; path=$capturePath; width=1; height=1 } | ConvertTo-Json -Compress))
[Console]::Out.WriteLine((@{ type='result-window-closed'; id='startup-close-0001' } | ConvertTo-Json -Compress))
Start-Sleep -Milliseconds 250
[Console]::Out.WriteLine((@{ type='capture'; id='startup-close-0001'; path=$capturePath; width=1; height=1 } | ConvertTo-Json -Compress))
Start-Sleep -Milliseconds 450
[Console]::Out.WriteLine((@{ type='model-settings'; id='startup-close-0001'; analysisProvider='beta'; analysisModel='vision-pro' } | ConvertTo-Json -Compress))
while ($true) {
  Start-Sleep -Milliseconds 100
  $control = Join-Path $StateDir 'helper-control.json'
  if (Test-Path $control) {
    try {
      $command = Get-Content -Raw $control | ConvertFrom-Json
      Remove-Item -LiteralPath $control -Force
      if ($command.action -eq 'exit') {
        [Console]::Out.WriteLine('{"type":"exit"}')
        exit 0
      }
    } catch {}
  }
}
`;
  const calls = [];
  const harness = await createHarness({
    fakeHelperScript,
    stream(request) {
      calls.push({
        system: String(request.system || ""),
        provider: request.provider,
        model: request.model,
      });
      return (async function* modelStream() {
        await new Promise((resolve) => {
          if (request.signal.aborted) {
            resolve();
            return;
          }
          request.signal.addEventListener("abort", resolve, { once: true });
          setTimeout(resolve, 150);
        });
        if (request.signal.aborted) throw new Error("startup capture closed");
        yield {
          type: "text-delta",
          index: 0,
          text: JSON.stringify({
            sourceLanguage: "en",
            sourceType: "sentence",
            recognizedText: "This result should stay closed.",
          }),
        };
        yield { type: "finish", reason: { kind: "stop" } };
      })();
    },
  });
  t.after(() => harness.close());

  await new Promise((resolve) => setTimeout(resolve, 1_400));
  assert.equal(
    calls.some((entry) => entry.system.includes("多语种翻译")),
    false,
    JSON.stringify(calls),
  );
  assert.equal(
    calls.some((entry) => entry.system.includes("多语种阅读理解教练")),
    false,
    JSON.stringify(calls),
  );
  assert.equal(
    calls.some((entry) => entry.provider === "beta"),
    false,
    JSON.stringify(calls),
  );
  const resultPath = path.join(harness.dataDir, "result-startup-close-0001.json");
  const result = await fs.readFile(resultPath, "utf8").then(JSON.parse).catch(() => null);
  assert.equal(result, null);
});

test("dictionary route accepts ECDICT CSV and exposes English-to-Chinese entries", async (t) => {
  const harness = await createHarness();
  t.after(() => harness.close());

  const csv = [
    "id,word,sw,phonetic,definition,translation,pos,collins,oxford,tag,bnc,frq,exchange,detail,audio",
    "1,example,example,ɪɡˈzɑːmpəl,\"a thing that illustrates a rule\",\"例子；实例\",n:100,5,1,cet4,1000,900,,,",
  ].join("\n");
  const imported = await harness.call("/dsh-screenshot-translator/dictionaries", {
    method: "POST",
    body: csv,
    contentType: "text/csv",
    headers: {
      "x-dictionary-filename": encodeURIComponent("ecdict.csv"),
    },
  });
  assert.equal(imported.status, 201, JSON.stringify(imported.body));
  assert.equal(imported.body.item.title, "ECDICT");
  assert.equal(imported.body.item.kind, "ecdict-csv");
  assert.equal(imported.body.item.language, "en");
  assert.equal(imported.body.item.termCount, 1);
  assert.match(imported.body.item.archiveFile, /\.csv$/);
});

test("dictionaryOnly reports unavailable dictionaries as retryable errors while normal lookup keeps the model result", async (t) => {
  let modelCalls = 0;
  const harness = await createHarness({
    blockDictionaryDataDir: true,
    stream() {
      modelCalls += 1;
      return (async function* modelStream() {
        yield {
          type: "text-delta",
          index: 0,
          text: JSON.stringify({
            words: [{
              word: "quick",
              dictionaryForm: "quick",
              meaningsZh: ["动作很快"],
            }],
          }),
        };
        yield { type: "finish", reason: { kind: "stop" } };
      })();
    },
  });
  t.after(() => harness.close());

  const status = await harness.call("/dsh-screenshot-translator/status");
  assert.equal(status.body.dictionaries.ready, false);

  const dictionaryOnly = await harness.call("/dsh-screenshot-translator/word-lookup", {
    method: "POST",
    body: JSON.stringify({
      text: "quick",
      sourceLanguage: "en",
      dictionaryOnly: true,
    }),
    contentType: "application/json",
  });
  assert.equal(dictionaryOnly.status, 503, JSON.stringify(dictionaryOnly.body));
  assert.equal(dictionaryOnly.body.ok, false);
  assert.equal(dictionaryOnly.body.code, "DICTIONARY_LOOKUP_FAILED");
  assert.equal(modelCalls, 0);

  const normal = await harness.call("/dsh-screenshot-translator/word-lookup", {
    method: "POST",
    body: JSON.stringify({
      text: "quick",
      context: "The quick fox.",
      sourceLanguage: "en",
      provider: "alpha",
      model: "text-basic",
    }),
    contentType: "application/json",
  });
  assert.equal(normal.status, 200, JSON.stringify(normal.body));
  assert.equal(normal.body.state, "resolved");
  assert.deepEqual(normal.body.word.modelMeaningsZh, ["动作很快"]);
  assert.equal(normal.body.word.dictionarySource, "");
  assert.equal(modelCalls, 1);
});

test("dictionaryOnly surfaces SQLite lookup failures while normal lookup remains resilient", async (t) => {
  let modelCalls = 0;
  const harness = await createHarness({
    stream() {
      modelCalls += 1;
      return (async function* modelStream() {
        yield {
          type: "text-delta",
          index: 0,
          text: JSON.stringify({
            words: [{
              word: "quick",
              dictionaryForm: "quick",
              meaningsZh: ["这里表示迅速"],
            }],
          }),
        };
        yield { type: "finish", reason: { kind: "stop" } };
      })();
    },
  });
  t.after(() => harness.close());

  const database = new DatabaseSync(
    path.join(harness.dictionaryDataDir, "dictionaries.sqlite3"),
  );
  database.exec("DROP TABLE terms");
  database.close();

  const dictionaryOnly = await harness.call("/dsh-screenshot-translator/word-lookup", {
    method: "POST",
    body: JSON.stringify({
      text: "quick",
      sourceLanguage: "en",
      dictionaryOnly: true,
    }),
    contentType: "application/json",
  });
  assert.equal(dictionaryOnly.status, 503, JSON.stringify(dictionaryOnly.body));
  assert.equal(dictionaryOnly.body.code, "DICTIONARY_LOOKUP_FAILED");
  assert.match(dictionaryOnly.body.error, /本地词典查询失败/);
  assert.equal(modelCalls, 0);

  const normal = await harness.call("/dsh-screenshot-translator/word-lookup", {
    method: "POST",
    body: JSON.stringify({
      text: "quick",
      context: "The quick fox.",
      sourceLanguage: "en",
      provider: "alpha",
      model: "text-basic",
    }),
    contentType: "application/json",
  });
  assert.equal(normal.status, 200, JSON.stringify(normal.body));
  assert.deepEqual(normal.body.word.modelMeaningsZh, ["这里表示迅速"]);
  assert.equal(normal.body.word.dictionarySource, "");
  assert.equal(modelCalls, 1);
});

test("word-lookup returns the analysis model context meaning with optional dictionary enrichment", async (t) => {
  const calls = [];
  const harness = await createHarness({
    stream(request) {
      const system = String(request.system || "");
      const userText = request.messages?.[0]?.content
        ?.map((part) => part.text || "")
        .join("\n") || "";
      calls.push({ request, system, userText });
      return (async function* modelStream() {
        if (!system.includes("多语种词汇助手")) {
          throw new Error("unexpected model stage");
        }
        const isUnknown = userText.includes("目标：quickly");
        yield {
          type: "text-delta",
          index: 0,
          text: JSON.stringify({
            words: [{
              word: isUnknown ? "quickly" : "quick",
              dictionaryForm: isUnknown ? "quickly" : "quick",
              phonetic: isUnknown ? "ˈkwɪkli" : "kwɪk",
              partOfSpeech: isUnknown ? "副词" : "形容词",
              meaningsZh: isUnknown ? ["在此处表示动作发生得很快"] : ["这里指动作迅速"],
              definitionEn: isUnknown ? "at a fast speed" : "moving fast",
            }],
          }),
        };
        yield { type: "finish", reason: { kind: "stop" } };
      })();
    },
  });
  t.after(() => harness.close());
  const csv = [
    "id,word,sw,phonetic,definition,translation,pos,collins,oxford,tag,bnc,frq,exchange,detail,audio",
    "1,quick,quick,kwɪk,\"moving fast\",\"快的；敏捷的\",adj:100,5,1,cet4,1000,900,,,",
  ].join("\n");
  const imported = await harness.call("/dsh-screenshot-translator/dictionaries", {
    method: "POST",
    body: csv,
    contentType: "text/csv",
    headers: {
      "x-dictionary-filename": encodeURIComponent("ecdict.csv"),
    },
  });
  assert.equal(imported.status, 201, JSON.stringify(imported.body));

  const dictionaryHit = await harness.call("/dsh-screenshot-translator/word-lookup", {
    method: "POST",
    body: JSON.stringify({
      text: "quick",
      sourceLanguage: "en",
      dictionaryOnly: true,
    }),
    contentType: "application/json",
  });
  assert.equal(dictionaryHit.status, 200, JSON.stringify(dictionaryHit.body));
  assert.equal(dictionaryHit.body.state, "dictionary");
  assert.equal(dictionaryHit.body.dictionaryOnly, true);
  assert.equal(dictionaryHit.body.word.word, "quick");
  assert.equal(dictionaryHit.body.word.dictionarySource, "ECDICT");
  assert.deepEqual(dictionaryHit.body.word.modelMeaningsZh, []);
  assert.deepEqual(dictionaryHit.body.words, [dictionaryHit.body.word]);
  assert.equal(calls.length, 0);

  const dictionaryMiss = await harness.call("/dsh-screenshot-translator/word-lookup", {
    method: "POST",
    body: JSON.stringify({
      text: "quickly",
      sourceLanguage: "en",
      dictionaryOnly: true,
    }),
    contentType: "application/json",
  });
  assert.equal(dictionaryMiss.status, 200, JSON.stringify(dictionaryMiss.body));
  assert.equal(dictionaryMiss.body.state, "miss");
  assert.equal(dictionaryMiss.body.dictionaryOnly, true);
  assert.equal(dictionaryMiss.body.word, null);
  assert.deepEqual(dictionaryMiss.body.words, []);
  assert.equal(calls.length, 0);

  const invalidDictionaryOnly = await harness.call(
    "/dsh-screenshot-translator/word-lookup",
    {
      method: "POST",
      body: JSON.stringify({
        text: "quick",
        sourceLanguage: "en",
        dictionaryOnly: "yes",
      }),
      contentType: "application/json",
    },
  );
  assert.equal(invalidDictionaryOnly.status, 400);
  assert.equal(
    invalidDictionaryOnly.body.code,
    "INVALID_WORD_LOOKUP_DICTIONARY_ONLY",
  );
  assert.equal(calls.length, 0);

  const matched = await harness.call("/dsh-screenshot-translator/word-lookup", {
    method: "POST",
    body: JSON.stringify({
      text: "quick",
      context: "The quick fox jumps.",
      sourceLanguage: "en",
      provider: "alpha",
      model: "text-basic",
      dictionaryOnly: false,
    }),
    contentType: "application/json",
  });
  assert.equal(matched.status, 200, JSON.stringify(matched.body));
  assert.equal(matched.body.state, "resolved");
  assert.equal(matched.body.dictionaryOnly, false);
  assert.equal(matched.body.provider, "alpha");
  assert.equal(matched.body.model, "text-basic");
  assert.equal(matched.body.word.word, "quick");
  assert.deepEqual(matched.body.words, [matched.body.word]);
  assert.deepEqual(matched.body.word.modelMeaningsZh, ["这里指动作迅速"]);
  assert.equal(matched.body.word.contextMeaningZh, "这里指动作迅速");
  assert.match(matched.body.word.meaningsZh.join(" "), /快的|敏捷的/);
  assert.equal(matched.body.word.dictionarySource, "ECDICT");
  assert.equal(calls[0].request.provider, "alpha");
  assert.equal(calls[0].request.model, "text-basic");
  assert.equal(
    calls[0].request.messages[0].content.some((part) => part.type === "image"),
    false,
  );

  const unmatched = await harness.call("/dsh-screenshot-translator/word-lookup", {
    method: "POST",
    body: JSON.stringify({
      text: "quickly",
      context: "The fox quickly ran away.",
      sourceLanguage: "en",
      provider: "alpha",
      model: "text-basic",
    }),
    contentType: "application/json",
  });
  assert.equal(unmatched.status, 200, JSON.stringify(unmatched.body));
  assert.deepEqual(unmatched.body.word.modelMeaningsZh, ["在此处表示动作发生得很快"]);
  assert.deepEqual(unmatched.body.word.meaningsZh, []);
  assert.equal(unmatched.body.word.contextMeaningZh, "在此处表示动作发生得很快");
  assert.equal(unmatched.body.word.dictionarySource, "");
  assert.equal(unmatched.body.word.dictionaryHeadword, "");

  const longContext = `quick ${"汉".repeat(19_994)}`;
  const unicodeBody = JSON.stringify({
    text: "quick",
    context: longContext,
    sourceLanguage: "en",
    provider: "alpha",
    model: "text-basic",
  });
  assert.ok(Buffer.byteLength(unicodeBody) > 32 * 1024);
  const unicodeContext = await harness.call("/dsh-screenshot-translator/word-lookup", {
    method: "POST",
    body: unicodeBody,
    contentType: "application/json",
  });
  assert.equal(unicodeContext.status, 200, JSON.stringify(unicodeContext.body));

  const oversizedRequest = makeRequest({
    method: "POST",
    body: "{}",
    headers: {
      "content-type": "application/json",
      "content-length": String(256 * 1024 + 1),
    },
  });
  const oversizedResponse = makeResponse();
  await harness.routes.get("/dsh-screenshot-translator/word-lookup")(
    oversizedRequest,
    oversizedResponse,
  );
  assert.equal(oversizedResponse.statusCode, 413);
  assert.equal(JSON.parse(oversizedResponse.body).code, "BODY_TOO_LARGE");

  const invalid = await harness.call("/dsh-screenshot-translator/word-lookup", {
    method: "POST",
    body: JSON.stringify({
      text: "quick",
      context: "The quick fox.",
      sourceLanguage: "en",
      provider: "alpha",
      model: "text-basic",
      extra: true,
    }),
    contentType: "application/json",
  });
  assert.equal(invalid.status, 400);
  assert.equal(invalid.body.code, "INVALID_WORD_LOOKUP_BODY");
});

test("word-lookup aborts its model request when the caller disconnects", async (t) => {
  let sawAbort = false;
  const harness = await createHarness({
    stream(request) {
      return (async function* cancellableStream() {
        await new Promise((resolve) => {
          const finish = () => {
            sawAbort = true;
            resolve();
          };
          if (request.signal.aborted) finish();
          else request.signal.addEventListener("abort", finish, { once: true });
        });
        throw new Error("aborted");
      })();
    },
  });
  t.after(() => harness.close());

  const body = JSON.stringify({
    text: "quick",
    context: "The quick fox.",
    sourceLanguage: "en",
    provider: "alpha",
    model: "text-basic",
  });
  const request = makeRequest({
    method: "POST",
    body,
    headers: {
      "content-type": "application/json",
      "content-length": String(Buffer.byteLength(body)),
    },
  });
  const response = makeResponse();
  const pending = harness.routes.get("/dsh-screenshot-translator/word-lookup")(request, response);
  await new Promise((resolve) => setTimeout(resolve, 20));
  request.emit("aborted");
  await pending;
  await new Promise((resolve) => setTimeout(resolve, 20));
  assert.equal(sawAbort, true);
});

test("routes make a missing helper explicit and recent/open keep a stable JSON contract", async (t) => {
  const harness = await createHarness();
  t.after(() => harness.close());

  const status = await harness.call("/dsh-screenshot-translator/status");
  assert.equal(status.status, 200);
  assert.equal(status.body.ok, true);
  assert.equal(status.body.initialized, true);
  assert.equal(status.body.initState, "ready");
  assert.equal(status.body.helper.state, "missing");
  assert.equal(status.body.helper.ready, false);
  assert.match(status.body.helper.error, /截图助手脚本不存在/);
  assert.equal(status.body.initError, null);
  assert.equal(status.body.dictionaries.ready, true);
  assert.equal(status.body.dictionaries.count, 0);
  assert.equal(status.body.dictionaries.dataDir, harness.dictionaryDataDir);

  const capture = await harness.call("/dsh-screenshot-translator/capture", {
    method: "POST",
    body: "{}",
    contentType: "application/json",
  });
  assert.equal(capture.status, 503);
  assert.equal(capture.body.ok, false);
  assert.equal(capture.body.code, "HELPER_UNAVAILABLE");

  const captureWrongMethod = await harness.call("/dsh-screenshot-translator/capture");
  assert.equal(captureWrongMethod.status, 405);

  const recent = await harness.call("/dsh-screenshot-translator/recent");
  assert.equal(recent.status, 200);
  assert.deepEqual(recent.body, { ok: true, items: [] });

  const open = await harness.call("/dsh-screenshot-translator/open", {
    method: "POST",
    body: JSON.stringify({ id: "missing-record" }),
    contentType: "application/json",
  });
  assert.equal(open.status, 404);
  assert.equal(open.body.ok, false);
  assert.equal(open.body.code, "RECENT_NOT_FOUND");

  const malformedOpen = await harness.call("/dsh-screenshot-translator/open", {
    method: "POST",
    body: JSON.stringify({ id: "x", extra: true }),
    contentType: "application/json",
  });
  assert.equal(malformedOpen.status, 400);
  assert.equal(malformedOpen.body.code, "INVALID_OPEN_BODY");
});

test("capture runs OCR first, analyzes without the image, and defers word definitions", async (t) => {
  const fakeHelperScript = String.raw`
param([string]$StateDir, [string]$Hotkey = 'Ctrl+Alt+Shift+F24')
$png = [Convert]::FromBase64String('iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII=')
$capturePath = Join-Path $StateDir 'capture-pipeline-test-0001.png'
[IO.File]::WriteAllBytes($capturePath, $png)
[Console]::Out.WriteLine((@{ type='ready'; hotkey='Ctrl+Alt+Shift+F24' } | ConvertTo-Json -Compress))
[Console]::Out.WriteLine((@{ type='model-settings'; ocrProvider='beta'; ocrModel='vision-pro'; analysisProvider='alpha'; analysisModel='text-basic' } | ConvertTo-Json -Compress))
Start-Sleep -Milliseconds 400
[Console]::Out.WriteLine((@{ type='capture'; id='pipeline-test-0001'; path=$capturePath; width=1; height=1 } | ConvertTo-Json -Compress))
while ($true) {
  Start-Sleep -Milliseconds 100
  $control = Join-Path $StateDir 'helper-control.json'
  if (Test-Path $control) {
    try {
      $command = Get-Content -Raw $control | ConvertFrom-Json
      Remove-Item -LiteralPath $control -Force
      if ($command.action -eq 'exit') {
        [Console]::Out.WriteLine('{"type":"exit"}')
        exit 0
      }
    } catch {}
  }
}
`;
  const calls = [];
  const harness = await createHarness({
    fakeHelperScript,
    stream(request) {
      const system = String(request.system || "");
      const content = request.messages?.[0]?.content || [];
      calls.push({
        system,
        provider: request.provider,
        model: request.model,
        hasImage: content.some((part) => part.type === "image"),
      });
      return (async function* modelStream() {
        if (system.includes("截图文字识别器")) {
          yield {
            type: "text-delta",
            index: 0,
            text: JSON.stringify({
              sourceLanguage: "en",
              sourceType: "sentence",
              recognizedText: "The quick fox.",
            }),
          };
          yield { type: "finish", reason: { kind: "stop" } };
          return;
        }
        if (system.includes("多语种翻译")) {
          await new Promise((resolve) => setTimeout(resolve, 100));
          yield {
            type: "text-delta",
            index: 0,
            text: JSON.stringify({ translationZh: "敏捷的狐狸。" }),
          };
          yield { type: "finish", reason: { kind: "stop" } };
          return;
        }
        if (system.includes("多语种阅读理解教练")) {
          await new Promise((resolve) => setTimeout(resolve, 250));
          yield {
            type: "text-delta",
            index: 0,
            text: JSON.stringify({
              explanation: "这句话是在描写一只动作很快的狐狸。",
            }),
          };
          yield { type: "finish", reason: { kind: "stop" } };
          return;
        }
        throw new Error("initial capture must not preload word definitions");
      })();
    },
  });
  t.after(() => harness.close());

  const resultPath = path.join(harness.dataDir, "result-pipeline-test-0001.json");
  const observedPhases = new Set();
  const phaseDeadline = Date.now() + 2_000;
  let result = null;
  while (Date.now() < phaseDeadline) {
    result = await fs.readFile(resultPath, "utf8").then(JSON.parse).catch(() => null);
    if (result?.phase) observedPhases.add(result.phase);
    if (observedPhases.has("ocr") && observedPhases.has("translation")) break;
    await new Promise((resolve) => setTimeout(resolve, 20));
  }
  assert.deepEqual(observedPhases, new Set(["ocr", "translation"]));
  const deadline = Date.now() + 5_000;
  while (Date.now() < deadline) {
    result = await fs.readFile(resultPath, "utf8").then(JSON.parse).catch(() => null);
    if (result?.structured?.explanation && result.partial !== true) break;
    await new Promise((resolve) => setTimeout(resolve, 50));
  }
  assert.equal(result?.partial, false, JSON.stringify(result));
  assert.equal(result.phase, "complete");
  assert.equal(result.status, "complete");
  assert.equal(result.structured.phase, "complete");
  assert.equal(result.structured.status, "complete");
  assert.equal(result.ocrProvider, "beta");
  assert.equal(result.ocrModel, "vision-pro");
  assert.equal(result.analysisProvider, "alpha");
  assert.equal(result.analysisModel, "text-basic");
  assert.equal(result.provider, "alpha");
  assert.equal(result.model, "text-basic");
  assert.equal(result.structured.recognizedText, "The quick fox.");
  assert.equal(result.structured.translationZh, "敏捷的狐狸。");
  assert.match(result.structured.explanation, /动作很快/);
  assert.deepEqual(result.structured.words, []);
  assert.equal(
    result.lookupUrl,
    "http://127.0.0.1:64173/dsh-screenshot-translator/word-lookup",
  );
  assert.equal(result.wordLookup.state, "deferred");
  assert.equal(result.wordLookup.url, result.lookupUrl);
  assert.equal(calls.length, 3, JSON.stringify(calls));
  assert.equal(calls[0].system.includes("截图文字识别器"), true);
  assert.equal(calls[0].provider, "beta");
  assert.equal(calls[0].hasImage, true);
  assert.equal(calls[1].hasImage, false);
  assert.equal(calls[2].hasImage, false);
  assert.deepEqual(
    new Set(calls.slice(1).map((entry) => `${entry.provider}/${entry.model}`)),
    new Set(["alpha/text-basic"]),
  );
  assert.equal(calls.some((entry) => entry.system.includes("words 数组最多包含 1 项")), false);
});

test("capture keeps a usable translation when the translation stream reaches max-tokens", async (t) => {
  const fakeHelperScript = String.raw`
param([string]$StateDir, [string]$Hotkey = 'Ctrl+Alt+Shift+F22')
$png = [Convert]::FromBase64String('iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII=')
$capturePath = Join-Path $StateDir 'capture-truncated-test-0001.png'
[IO.File]::WriteAllBytes($capturePath, $png)
[Console]::Out.WriteLine((@{ type='ready'; hotkey='Ctrl+Alt+Shift+F22' } | ConvertTo-Json -Compress))
Start-Sleep -Milliseconds 200
[Console]::Out.WriteLine((@{ type='capture'; id='truncated-test-0001'; path=$capturePath; width=1; height=1 } | ConvertTo-Json -Compress))
while ($true) {
  Start-Sleep -Milliseconds 100
  $control = Join-Path $StateDir 'helper-control.json'
  if (Test-Path $control) {
    try {
      $command = Get-Content -Raw $control | ConvertFrom-Json
      Remove-Item -LiteralPath $control -Force
      if ($command.action -eq 'exit') {
        [Console]::Out.WriteLine('{"type":"exit"}')
        exit 0
      }
    } catch {}
  }
}
`;
  const harness = await createHarness({
    fakeHelperScript,
    stream(request) {
      const system = String(request.system || "");
      return (async function* modelStream() {
        if (system.includes("截图文字识别器")) {
          yield {
            type: "text-delta",
            index: 0,
            text: JSON.stringify({
              sourceLanguage: "en",
              sourceType: "sentence",
              recognizedText: "A useful partial translation.",
            }),
          };
          yield { type: "finish", reason: { kind: "stop" } };
          return;
        }
        if (system.includes("多语种翻译")) {
          yield {
            type: "text-delta",
            index: 0,
            text: '{"translationZh":"这是一段可用的部分译文"',
          };
          yield { type: "finish", reason: { kind: "max-tokens" } };
          return;
        }
        if (system.includes("多语种阅读理解教练")) {
          yield {
            type: "text-delta",
            index: 0,
            text: JSON.stringify({
              explanation: "这句原文说有一个有用的部分译文。",
            }),
          };
          yield { type: "finish", reason: { kind: "stop" } };
          return;
        }
        throw new Error("unexpected model stage");
      })();
    },
  });
  t.after(() => harness.close());

  const resultPath = path.join(harness.dataDir, "result-truncated-test-0001.json");
  const deadline = Date.now() + 4_000;
  let result = null;
  while (Date.now() < deadline) {
    result = await fs.readFile(resultPath, "utf8").then(JSON.parse).catch(() => null);
    if (result?.partial === false && result?.phase === "complete") break;
    await new Promise((resolve) => setTimeout(resolve, 50));
  }
  assert.equal(result?.ok, true, JSON.stringify(result));
  assert.equal(result.phase, "complete");
  assert.equal(result.structured.translationZh, "这是一段可用的部分译文");
  assert.equal(result.truncated, true);
  assert.match(result.warning, /保留可用部分译文/);
  assert.match(result.translationWarning, /保留可用部分译文/);
  assert.match(result.structured.explanation, /部分译文/);
});

test("model stream joins text and rejects error, aborted, missing, and incomplete finishes", async () => {
  const {
    collectModelStream,
    extractJsonStringField,
    parseModelResult,
    buildSystemPrompt,
    DEFAULT_PROMPT_DOCUMENT,
  } = internals;

  async function* successfulStream() {
    yield { type: "text-delta", index: 0, text: "第一段" };
    yield { type: "text-delta", index: 0, text: "，第二段。" };
    yield { type: "finish", reason: { kind: "stop" } };
  }
  assert.equal(await collectModelStream(successfulStream()), "第一段，第二段。");

  const progressiveChunks = [];
  async function* progressiveStream() {
    yield { type: "text-delta", index: 0, text: `{"recognizedText":"${"source text ".repeat(4)}"` };
    yield { type: "text-delta", index: 0, text: `,"translationZh":"第一段","translationEn":""}` };
    yield { type: "finish", reason: { kind: "stop" } };
  }
  await collectModelStream(progressiveStream(), {
    onText(text) {
      progressiveChunks.push(text);
    },
  });
  assert.ok(progressiveChunks.length > 0);
  assert.equal(
    extractJsonStringField(progressiveChunks.at(-1), "translationZh"),
    "第一段",
  );

  async function* errorStream() {
    yield { type: "text-delta", index: 0, text: "partial" };
    yield {
      type: "finish",
      reason: {
        kind: "error",
        failure: { message: "upstream exploded", code: "UPSTREAM_ERROR" },
      },
    };
  }
  await assert.rejects(
    collectModelStream(errorStream()),
    (error) => error.code === "UPSTREAM_ERROR" && /upstream exploded/.test(error.message),
  );

  async function* abortedStream() {
    yield {
      type: "finish",
      reason: {
        kind: "aborted",
        failure: { message: "cancelled by test", code: "ABORTED_BY_TEST" },
      },
    };
  }
  await assert.rejects(
    collectModelStream(abortedStream()),
    (error) => error.code === "ABORTED_BY_TEST",
  );

  async function* missingFinishStream() {
    yield { type: "text-delta", index: 0, text: "no finish" };
  }
  await assert.rejects(
    collectModelStream(missingFinishStream()),
    (error) => error.code === "MODEL_FINISH_MISSING",
  );

  async function* maxTokensStream() {
    yield { type: "text-delta", index: 0, text: "truncated" };
    yield { type: "finish", reason: { kind: "max-tokens" } };
  }
  await assert.rejects(
    collectModelStream(maxTokensStream()),
    (error) => error.code === "MODEL_INCOMPLETE",
  );

  const parsed = parseModelResult(`\`\`\`json
{
  "sourceLanguage": "en",
  "sourceType": "sentence",
  "recognizedText": "The early bird catches the worm.",
  "translationZh": "早起的鸟儿有虫吃。",
  "translationEn": "Those who start early gain the advantage.",
  "words": [{"word":"catches","dictionaryForm":"catch","phonetic":"/ˈkætʃɪz/","partOfSpeech":"verb","meaningsZh":["抓住"]}],
  "explanation": "这句话用早起鸟儿的画面说明先行动的人更容易得到机会。",
  "markdown": "## 原文\\nThe early bird catches the worm."
}
\`\`\``);
  assert.equal(parsed.parsed, true);
  assert.equal(parsed.structured.sourceLanguage, "en");
  assert.equal(parsed.structured.sourceType, "sentence");
  assert.equal(parsed.structured.words[0].word, "catches");
  assert.equal(parsed.structured.words[0].dictionaryForm, "catch");
  assert.equal(parsed.structured.words[0].phonetic, "/ˈkætʃɪz/");
  assert.match(parsed.structured.explanation, /早起鸟儿/);
  assert.match(parsed.markdown, /^## 原文/);

  const parsedWithoutMarkdown = parseModelResult(
    JSON.stringify({
      sourceLanguage: "en",
      sourceType: "sentence",
      recognizedText: "Practice makes perfect.",
      translationZh: "熟能生巧。",
      words: [{ word: "Practice", phonetic: "ˈpræktɪs", partOfSpeech: "noun", meaningsZh: ["练习"] }],
      explanation: "这句话是在说反复练习会带来熟练，强调练习和进步之间的关系。",
    }),
  );
  assert.match(parsedWithoutMarkdown.markdown, /## 原文/);
  assert.match(parsedWithoutMarkdown.markdown, /## 译文/);
  assert.match(parsedWithoutMarkdown.markdown, /## 单词释义/);
  assert.match(parsedWithoutMarkdown.markdown, /## 意思拆解/);

  const japaneseParsed = parseModelResult(
    JSON.stringify({
      sourceLanguage: "ja",
      sourceType: "sentence",
      recognizedText: "目瞑んな",
      translationZh: "别闭上眼睛。",
      translationEn: "Do not close your eyes.",
      words: [
        {
          word: "目",
          dictionaryForm: "目",
          phonetic: "め",
          partOfSpeech: "名词",
          meaningsZh: ["眼睛"],
          definitionEn: "eye",
        },
        {
          word: "瞑んな",
          dictionaryForm: "瞑る",
          phonetic: "つむんな",
          partOfSpeech: "五段动词",
          meaningsZh: ["闭上"],
        },
      ],
      explanation: "「目瞑んな」是口语里的否定命令，意思是让对方不要闭眼，语气直接而急促。",
    }),
  );
  assert.equal(japaneseParsed.structured.words.length, 2);
  assert.equal(japaneseParsed.structured.words[0].dictionaryForm, "目");
  assert.equal(japaneseParsed.structured.words[0].definitionEn, "");
  assert.equal(japaneseParsed.structured.translationEn, "");
  assert.match(japaneseParsed.structured.explanation, /不要闭眼/);

  const recoveredTruncatedExplanation = internals.parseModelResult(
    '{"translationEn":"","explanation":"力を失えば、私たちには価値がない。'
      + "这里把力量看成价值的前提，语气冷静而沉重。"
      + "“何の価値もない”表示完全没有价值。",
  );
  assert.equal(recoveredTruncatedExplanation.parsed, true);
  assert.equal(recoveredTruncatedExplanation.recovered, true);
  assert.equal(recoveredTruncatedExplanation.structured.translationEn, "");
  assert.match(recoveredTruncatedExplanation.structured.explanation, /^力を失えば/);
  assert.doesNotMatch(
    recoveredTruncatedExplanation.structured.explanation,
    /translationEn|"explanation"|^\s*\{/,
  );

  const recoveredUnescapedQuote = internals.parseModelResult(
    '{"translationEn":"","explanation":"他说"你好"，随后停顿。',
  );
  assert.equal(recoveredUnescapedQuote.parsed, true);
  assert.match(recoveredUnescapedQuote.structured.explanation, /他说"你好"/);
  assert.doesNotMatch(recoveredUnescapedQuote.structured.explanation, /translationEn|explanation/);

  const rejectedJsonOnlyExplanation = internals.cleanModelFieldText(
    '{"translationEn":"","words":[]}',
    "explanation",
  );
  assert.equal(rejectedJsonOnlyExplanation, "");
  assert.equal(internals.extractLooseJsonStringField(
    '{"explanation":"第一行\\n第二行',
    "explanation",
  ), "第一行\n第二行");

  const broadSource = Array.from({ length: 65 }, (_, index) => `term${index}`).join(" ");
  const broadWords = [
    { word: "term0", meaningsZh: ["词 0"] },
    ...Array.from({ length: 65 }, (_, index) => ({
      word: `term${index}`,
      meaningsZh: [`词 ${index}`],
    })),
    { word: "notInSource", meaningsZh: ["不应保留"] },
  ];
  const broadParsed = parseModelResult(
    JSON.stringify({
      sourceType: "paragraph",
      recognizedText: broadSource,
      translationZh: "宽词表测试",
      words: broadWords,
    }),
  );
  assert.equal(broadParsed.structured.words.length, 60);
  assert.equal(broadParsed.structured.words[0].word, "term0");
  assert.equal(broadParsed.structured.words[59].word, "term59");
  assert.equal(
    broadParsed.structured.words.some((entry) => entry.word === "notInSource"),
    false,
  );

  assert.equal(internals.normalizeSourceLanguage("", "目瞑んな"), "ja");
  assert.equal(internals.normalizeSourceLanguage("", "The quick fox"), "en");
  assert.equal(internals.normalizeSourceLanguage("Japanese", ""), "ja");
  assert.equal(internals.sourceLanguageLabel("ja"), "日语");
  assert.match(DEFAULT_PROMPT_DOCUMENT, /OCR 阶段/);
  assert.match(DEFAULT_PROMPT_DOCUMENT, /纯译文阶段/);
  assert.match(DEFAULT_PROMPT_DOCUMENT, /按需语境释义阶段/);
  assert.match(DEFAULT_PROMPT_DOCUMENT, /意思拆解阶段/);
  assert.match(DEFAULT_PROMPT_DOCUMENT, /可理解输入/);
  assert.match(DEFAULT_PROMPT_DOCUMENT, /不要使用“主谓宾/);
  assert.match(DEFAULT_PROMPT_DOCUMENT, /只包含译文本身/);
  assert.match(DEFAULT_PROMPT_DOCUMENT, /sourceLanguage/);
  assert.match(DEFAULT_PROMPT_DOCUMENT, /dictionaryForm/);
  assert.match(DEFAULT_PROMPT_DOCUMENT, /"explanation"/);
  assert.match(DEFAULT_PROMPT_DOCUMENT, /日语及其他语言必须返回空字符串/);
  assert.match(DEFAULT_PROMPT_DOCUMENT, /第一句必须用原文语言复述核心意思/);
  assert.match(DEFAULT_PROMPT_DOCUMENT, /中文说明通常只用两到三句/);
  assert.match(DEFAULT_PROMPT_DOCUMENT, /完整闭合 JSON 对象/);
  assert.doesNotMatch(DEFAULT_PROMPT_DOCUMENT, /"understanding"/);
  assert.doesNotMatch(DEFAULT_PROMPT_DOCUMENT, /"grammar"\s*:/);
  assert.doesNotMatch(DEFAULT_PROMPT_DOCUMENT, /"markdown"\s*:/);
  assert.equal(buildSystemPrompt(""), DEFAULT_PROMPT_DOCUMENT);

  const ocrPrompt = buildSystemPrompt("", "ocr");
  assert.match(ocrPrompt, /截图文字识别器/);
  assert.match(ocrPrompt, /recognizedText/);
  assert.doesNotMatch(ocrPrompt, /translationZh/);
  const translationPrompt = buildSystemPrompt("英文改写保持 B1 难度。", "translation");
  assert.match(translationPrompt, /你是一名严谨的多语种翻译/);
  assert.match(translationPrompt, /translationZh.*只包含译文本身/s);
  assert.doesNotMatch(translationPrompt, /recognizedText.*严格识别/s);
  const wordsPrompt = buildSystemPrompt("", "word-lookup");
  assert.match(wordsPrompt, /多语种词汇助手/);
  assert.match(wordsPrompt, /words 数组最多包含 1 项/);
  assert.match(wordsPrompt, /原文中的表面形式/);
  assert.match(wordsPrompt, /dictionaryForm/);
  assert.match(wordsPrompt, /即使本地词典没有对应词条/);
  const meaningPrompt = buildSystemPrompt("", "meaning");
  assert.match(meaningPrompt, /可理解输入/);
  assert.match(meaningPrompt, /不要使用“主谓宾/);
  assert.match(meaningPrompt, /日语及其他语言必须返回空字符串/);
  assert.match(meaningPrompt, /目标语言给出一句明显更简单的复述/);
  assert.match(meaningPrompt, /不分点、不编号/);
  assert.match(meaningPrompt, /不输出 Markdown、代码块、字段名/);
  const customizedPrompt = buildSystemPrompt("先用一句白话概括，英文改写保持 B1 难度。", "meaning");
  assert.match(customizedPrompt, /用户自定义的回复风格要求/);
  assert.match(customizedPrompt, /B1 难度/);
  assert.match(customizedPrompt, /不能改变 JSON 字段结构/);
  assert.ok(customizedPrompt.startsWith(meaningPrompt));
});
