import assert from "node:assert/strict";
import { promises as fs } from "node:fs";
import os from "node:os";
import path from "node:path";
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

  const textOnlyModel = await harness.call("/dsh-screenshot-translator/settings", {
    method: "POST",
    body: JSON.stringify({ provider: "alpha", model: "text-basic" }),
    contentType: "application/json",
  });
  assert.equal(textOnlyModel.status, 400);
  assert.equal(textOnlyModel.body.code, "MODEL_DOES_NOT_SUPPORT_IMAGES");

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
      provider: "beta",
      model: "vision-pro",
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
  const status = await harness.call("/dsh-screenshot-translator/status");
  assert.equal(status.body.settings.hoverLookup, false);
  assert.equal(status.body.settings.selectionLookup, true);
  assert.equal(status.body.settings.fontScale, 125);
  assert.equal(status.body.settings.provider, "alpha");
  assert.equal(status.body.settings.model, "vision-lite");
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

test("word and meaning requests publish independently instead of leaving a finished tab waiting", async (t) => {
  const fakeHelperScript = String.raw`
param([string]$StateDir, [string]$Hotkey = 'Ctrl+Alt+Shift+F24')
$png = [Convert]::FromBase64String('iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII=')
$capturePath = Join-Path $StateDir 'capture-latency-test-0001.png'
[IO.File]::WriteAllBytes($capturePath, $png)
[Console]::Out.WriteLine((@{ type='ready'; hotkey='Ctrl+Alt+Shift+F24' } | ConvertTo-Json -Compress))
Start-Sleep -Milliseconds 120
[Console]::Out.WriteLine((@{ type='capture'; id='latency-test-0001'; path=$capturePath; width=1; height=1 } | ConvertTo-Json -Compress))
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
        if (system.includes("多语种翻译")) {
          yield {
            type: "text-delta",
            index: 0,
            text: JSON.stringify({
              sourceLanguage: "en",
              sourceType: "sentence",
              recognizedText: "The quick fox.",
              translationZh: "敏捷的狐狸。",
            }),
          };
          yield { type: "finish", reason: { kind: "stop" } };
          return;
        }
        if (system.includes("多语种词汇助手")) {
          await new Promise((resolve) => setTimeout(resolve, 100));
          yield {
            type: "text-delta",
            index: 0,
            text: JSON.stringify({
              words: [{
                word: "quick",
                dictionaryForm: "quick",
                phonetic: "kwɪk",
                partOfSpeech: "形容词",
                meaningsZh: ["敏捷的"],
                definitionEn: "moving fast",
              }],
            }),
          };
          yield { type: "finish", reason: { kind: "stop" } };
          return;
        }
        await new Promise((resolve) => setTimeout(resolve, 1_200));
        yield {
          type: "text-delta",
          index: 0,
          text: JSON.stringify({
            explanation: "这句话是在描写一只动作很快的狐狸。",
            translationEn: "The fast fox.",
          }),
        };
        yield { type: "finish", reason: { kind: "stop" } };
      })();
    },
  });
  t.after(() => harness.close());

  const resultPath = path.join(harness.dataDir, "result-latency-test-0001.json");
  const deadline = Date.now() + 3_000;
  let interim = null;
  while (Date.now() < deadline) {
    interim = await fs.readFile(resultPath, "utf8").then(JSON.parse).catch(() => null);
    if (interim?.partial === true && interim.structured?.words?.length === 1) break;
    await new Promise((resolve) => setTimeout(resolve, 50));
  }
  assert.equal(interim?.partial, true, JSON.stringify(interim));
  assert.equal(interim.structured.words.length, 1);
  assert.equal(interim.structured.words[0].word, "quick");
  assert.equal(interim.structured.explanation, "");
  assert.equal(interim.meaningWarning, undefined);

  const finalDeadline = Date.now() + 5_000;
  let finalResult = null;
  while (Date.now() < finalDeadline) {
    finalResult = await fs.readFile(resultPath, "utf8").then(JSON.parse).catch(() => null);
    if (finalResult?.structured?.words?.length === 1 &&
      finalResult?.structured?.explanation) break;
    await new Promise((resolve) => setTimeout(resolve, 50));
  }
  assert.match(finalResult.structured.explanation, /动作很快/);
  assert.equal(finalResult.structured.words[0].word, "quick");
  assert.equal(finalResult.warning, undefined);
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
  assert.match(DEFAULT_PROMPT_DOCUMENT, /纯译文阶段/);
  assert.match(DEFAULT_PROMPT_DOCUMENT, /单词释义阶段/);
  assert.match(DEFAULT_PROMPT_DOCUMENT, /意思拆解阶段/);
  assert.match(DEFAULT_PROMPT_DOCUMENT, /可理解输入/);
  assert.match(DEFAULT_PROMPT_DOCUMENT, /不要把主谓宾/);
  assert.match(DEFAULT_PROMPT_DOCUMENT, /只包含译文本身/);
  assert.match(DEFAULT_PROMPT_DOCUMENT, /sourceLanguage/);
  assert.match(DEFAULT_PROMPT_DOCUMENT, /dictionaryForm/);
  assert.match(DEFAULT_PROMPT_DOCUMENT, /"explanation"/);
  assert.match(DEFAULT_PROMPT_DOCUMENT, /日语及其他语言必须返回空字符串/);
  assert.match(DEFAULT_PROMPT_DOCUMENT, /一整段连贯/);
  assert.doesNotMatch(DEFAULT_PROMPT_DOCUMENT, /"understanding"/);
  assert.doesNotMatch(DEFAULT_PROMPT_DOCUMENT, /"grammar"\s*:/);
  assert.doesNotMatch(DEFAULT_PROMPT_DOCUMENT, /"markdown"\s*:/);
  assert.equal(buildSystemPrompt(""), DEFAULT_PROMPT_DOCUMENT);

  const translationPrompt = buildSystemPrompt("英文改写保持 B1 难度。", "translation");
  assert.match(translationPrompt, /你是一名严谨的多语种翻译/);
  assert.match(translationPrompt, /sourceLanguage/);
  assert.match(translationPrompt, /translationZh.*只包含译文本身/s);
  const wordsPrompt = buildSystemPrompt("", "words");
  assert.match(wordsPrompt, /多语种词汇助手/);
  assert.match(wordsPrompt, /无空格语言也必须切分/);
  assert.match(wordsPrompt, /原文中的表面形式/);
  assert.match(wordsPrompt, /dictionaryForm/);
  const meaningPrompt = buildSystemPrompt("", "meaning");
  assert.match(meaningPrompt, /可理解输入/);
  assert.match(meaningPrompt, /不要把主谓宾/);
  assert.match(meaningPrompt, /日语及其他语言必须返回空字符串/);
  assert.match(meaningPrompt, /不要分点、编号/);
  const customizedPrompt = buildSystemPrompt("先用一句白话概括，英文改写保持 B1 难度。", "meaning");
  assert.match(customizedPrompt, /用户自定义的回复风格要求/);
  assert.match(customizedPrompt, /B1 难度/);
  assert.match(customizedPrompt, /不能改变 JSON 字段结构/);
  assert.ok(customizedPrompt.startsWith(meaningPrompt));
});
