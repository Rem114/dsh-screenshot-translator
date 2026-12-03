import assert from "node:assert/strict";
import { promises as fs } from "node:fs";
import os from "node:os";
import path from "node:path";
import { DatabaseSync } from "node:sqlite";
import test from "node:test";

import {
  __screenshotTranslatorTest as translatorInternals,
} from "../../lib/screenshot-translator.js";
import { createYomitanDictionaryStore } from "../../lib/yomitan-dictionary.js";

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

function japaneseDictionaryArchive() {
  return createStoredZip({
    "index.json": JSON.stringify({
      title: "小学館 日中・日中辞典",
      revision: "2025.09.22",
      format: 3,
      author: "test",
      attribution: "CC BY-SA 4.0",
      sourceLanguage: "ja",
      targetLanguage: "zh",
    }),
    "tag_bank_1.json": JSON.stringify([
      ["n", "partOfSpeech", 0, "noun", 0],
      ["v5r", "partOfSpeech", 1, "Godan verb", 0],
    ]),
    "term_bank_1.json": JSON.stringify([
      [
        "目",
        "め",
        "n",
        "",
        100,
        [
          {
            type: "structured-content",
            content: {
              tag: "div",
              content: [
                {
                  tag: "div",
                  content: ["眼睛"],
                  data: { orgtag: "meaning" },
                  lang: "zh",
                },
                {
                  tag: "div",
                  content: [
                    {
                      tag: "span",
                      content: ["目を見る"],
                      data: { previous_jae: "" },
                    },
                    {
                      tag: "span",
                      content: ["看东西．"],
                      data: { previous_ja_cn: "" },
                      lang: "zh",
                    },
                  ],
                  data: { delimiter: "¶", orgtag: "example" },
                },
              ],
            },
          },
        ],
        1,
        "",
      ],
      [
        "瞑る",
        "つむる",
        "v5r",
        "v5r",
        80,
        [
          {
            type: "structured-content",
            content: {
              tag: "ul",
              content: [
                { tag: "li", content: "闭上眼睛" },
                { tag: "li", content: "合上眼睛" },
              ],
            },
          },
        ],
        2,
        "",
      ],
      ["大丈夫", "だいじょうふ", "", "", 100, ["男子汉"], 3, ""],
      ["大丈夫", "だいじょうぶ", "", "", 80, ["不要紧；没问题"], 4, ""],
      ["使う", "つかう", "v5u", "v5u", 100, ["使用；用"], 5, ""],
      ["渡す", "わたす", "v5s", "v5s", 100, ["递交；交给"], 6, ""],
    ]),
  });
}

test("Yomitan lookup prefers imported Japanese definitions and keeps model meanings as fallback", async (t) => {
  const root = await fs.mkdtemp(path.join(os.tmpdir(), "dsh-yomitan-test-"));
  const store = createYomitanDictionaryStore({ dataDir: root });
  await store.initialize();
  t.after(async () => {
    store.close();
    await fs.rm(root, { recursive: true, force: true });
  });

  const item = await store.importArchive(japaneseDictionaryArchive(), "shogakukan.zip");
  assert.equal(item.title, "小学館 日中・日中辞典");
  assert.equal(item.language, "ja");
  assert.equal(item.termCount, 6);
  assert.equal(item.enabled, true);
  assert.equal((await fs.stat(path.join(root, item.archiveFile))).isFile(), true);

  const enriched = store.enrichWords(
    [
      {
        word: "目",
        dictionaryForm: "目",
        phonetic: "",
        partOfSpeech: "",
        meaningsZh: ["模型释义"],
      },
      {
        word: "瞑んな",
        dictionaryForm: "瞑る",
        phonetic: "つむんな",
        partOfSpeech: "五段动词",
        meaningsZh: ["模型释义"],
      },
      {
        word: "彼",
        dictionaryForm: "彼",
        phonetic: "",
        partOfSpeech: "",
        meaningsZh: ["他"],
      },
      {
        word: "大丈夫",
        dictionaryForm: "大丈夫",
        phonetic: "だいじょうぶ",
        partOfSpeech: "",
        meaningsZh: ["模型释义"],
      },
    ],
    "ja",
  );
  assert.match(enriched[0].meaningsZh[0], /眼睛\n目を見る\n看东西．/u);
  assert.deepEqual(enriched[0].modelMeaningsZh, ["模型释义"]);
  assert.match(enriched[0].dictionarySource, /小学館/);
  assert.match(enriched[0].dictionaryAttribution, /CC BY-SA/);
  assert.equal(enriched[0].dictionaryReading, "め");
  assert.match(enriched[1].meaningsZh[0], /闭上眼睛/);
  assert.match(enriched[1].meaningsZh[0], /合上眼睛/);
  assert.equal(enriched[2].meaningsZh[0], "他");
  assert.equal(enriched[3].meaningsZh[0], "不要紧；没问题");
  assert.match(enriched[3].meaningsZh[1], /男子汉/);

  const disabled = await store.setEnabled(item.id, false);
  assert.equal(disabled.enabled, false);
  const withoutDictionary = store.enrichWords(
    [{ word: "目", dictionaryForm: "目", meaningsZh: ["模型释义"] }],
    "ja",
  );
  assert.deepEqual(withoutDictionary[0].meaningsZh, ["模型释义"]);
  assert.equal(withoutDictionary[0].dictionarySource, undefined);

  await store.remove(item.id);
  assert.deepEqual(store.list(), []);
  await assert.rejects(
    fs.stat(path.join(root, item.archiveFile)),
    (error) => error.code === "ENOENT",
  );
});

test("Japanese lookup preserves single-character and complete inflected spans", async (t) => {
  const root = await fs.mkdtemp(path.join(os.tmpdir(), "dsh-japanese-span-test-"));
  const store = createYomitanDictionaryStore({ dataDir: root });
  await store.initialize();
  t.after(async () => {
    store.close();
    await fs.rm(root, { recursive: true, force: true });
  });
  await store.importArchive(japaneseDictionaryArchive(), "shogakukan.zip");

  const lookup = translatorInternals.buildJapaneseLookupData(
    "彼は使っている",
    "ja",
    store,
  );
  assert.deepEqual(
    lookup.segments
      .filter((segment) => segment.kind === "fallback")
      .map((segment) => segment.text),
    ["彼", "は", "使", "って", "いる"],
  );
  const stem = lookup.words.find((word) => word.word === "使");
  assert.ok(stem, "the single-character source span should remain lookupable");
  assert.equal(stem.dictionaryForm, "使う");
  assert.match(stem.meaningsZh[0], /使用/);

  const phraseLookup = translatorInternals.buildJapaneseLookupData(
    "人使いが荒い",
    "ja",
    store,
  );
  assert.deepEqual(
    phraseLookup.segments
      .filter((segment) => segment.kind === "fallback")
      .map((segment) => segment.text),
    ["人", "使い", "が", "荒い"],
  );
  assert.ok(
    !phraseLookup.segments.some(
      (segment) => segment.kind === "fallback" && segment.text === "人使いが荒い",
    ),
  );

  const negativeLookup = translatorInternals.buildJapaneseLookupData(
    "これで気を使わずに済む",
    "ja",
    store,
  );
  const negativeWord = negativeLookup.words.find((word) => word.word === "使わず");
  assert.ok(negativeWord, "the complete negative verb form should remain lookupable");
  assert.equal(negativeWord.dictionaryForm, "使う");
  assert.match(negativeWord.meaningsZh[0], /使用/);
  assert.ok(
    negativeLookup.segments.some(
      (segment) =>
        segment.kind === "dictionary"
        && segment.text === "使わず"
        && segment.start === 5,
    ),
    "the matched dictionary span should preserve the complete inflected form",
  );
  const dictionaryFallback = translatorInternals.dictionaryFallbackWords(
    [],
    negativeLookup.words,
  );
  assert.equal(dictionaryFallback.length, negativeLookup.words.length);
  assert.equal(dictionaryFallback.find((word) => word.word === "使わず")?.dictionaryForm, "使う");
  assert.deepEqual(
    translatorInternals.dictionaryFallbackWords([{ word: "模型词条" }], negativeLookup.words),
    [{ word: "模型词条" }],
    "model-provided words must remain the primary display source",
  );

  const stemLookup = translatorInternals.buildJapaneseLookupData(
    "人知れず渡さねばならない",
    "ja",
    store,
  );
  const verbStem = stemLookup.words.find((word) => word.word === "渡さ");
  assert.ok(verbStem, "the dictionary-backed verb stem should remain lookupable");
  assert.equal(verbStem.dictionaryForm, "渡す");
  assert.ok(
    stemLookup.segments.some(
      (segment) =>
        segment.kind === "dictionary"
        && segment.text === "渡さ"
        && segment.start === 4,
    ),
    "the verb stem span should include the content word before its kana suffix",
  );
});

test("ECDICT CSV import provides English-to-Chinese meanings and dictionary-form lookup", async (t) => {
  const root = await fs.mkdtemp(path.join(os.tmpdir(), "dsh-ecdict-csv-"));
  const store = createYomitanDictionaryStore({ dataDir: root });
  await store.initialize();
  t.after(async () => {
    store.close();
    await fs.rm(root, { recursive: true, force: true });
  });

  const csv = [
    "id,word,sw,phonetic,definition,translation,pos,collins,oxford,tag,bnc,frq,exchange,detail,audio",
    '1,perceive,perceive,pəˈsiːv,"to become aware of something\\nthrough the senses","察觉；感知\\n理解","v:100",5,1,"cet4 toefl",1200,1300,"d:perceived/p:perceived/3:perceives/i:perceiving",,',
    '2,apple,apple,ˈæpəl,"the round fruit of a tree","苹果","n:100",5,1,"cet4",900,1000,,,',
  ].join("\n");
  const item = await store.importEcdictCsv(Buffer.from(csv, "utf8"), "ecdict.csv");
  assert.equal(item.title, "ECDICT");
  assert.equal(item.kind, "ecdict-csv");
  assert.equal(item.language, "en");
  assert.equal(item.termCount, 2);
  assert.match(item.attribution, /MIT/);

  const words = store.enrichWords(
    [
      {
        word: "perceived",
        dictionaryForm: "perceive",
        phonetic: "pəˈsiːvd",
        meaningsZh: ["模型语境义"],
      },
      {
        word: "目",
        dictionaryForm: "目",
        meaningsZh: ["眼睛"],
      },
    ],
    "en",
  );
  assert.match(words[0].meaningsZh[0], /察觉/);
  assert.match(words[0].meaningsZh[0], /英文释义/);
  assert.equal(words[0].dictionaryHeadword, "perceive");
  assert.equal(words[0].dictionarySource, "ECDICT");
  assert.match(words[0].dictionaryAttribution, /MIT/);
  assert.match(words[0].partOfSpeech, /动词/);
  assert.match(words[0].partOfSpeech, /cet4/);
  assert.deepEqual(words[0].modelMeaningsZh, ["模型语境义"]);
  assert.equal(words[1].dictionarySource, undefined);
  assert.deepEqual(words[1].meaningsZh, ["眼睛"]);

  const japaneseLookupForEnglishWord = store.enrichWords(
    [{ word: "apple", dictionaryForm: "apple", meaningsZh: ["模型释义"] }],
    "ja",
  );
  assert.equal(japaneseLookupForEnglishWord[0].dictionarySource, undefined);
  assert.deepEqual(japaneseLookupForEnglishWord[0].meaningsZh, ["模型释义"]);
});

test("ECDICT SQLite import streams the stardict table into the shared dictionary index", async (t) => {
  const root = await fs.mkdtemp(path.join(os.tmpdir(), "dsh-ecdict-sqlite-"));
  const sourcePath = path.join(root, "stardict.db");
  const source = new DatabaseSync(sourcePath);
  source.exec(`
    CREATE TABLE stardict (
      id INTEGER PRIMARY KEY,
      word TEXT NOT NULL,
      phonetic TEXT,
      definition TEXT,
      translation TEXT,
      pos TEXT,
      collins INTEGER,
      oxford INTEGER,
      tag TEXT,
      bnc INTEGER,
      frq INTEGER,
      exchange TEXT
    );
    INSERT INTO stardict VALUES (
      1, 'example', 'ɪɡˈzɑːmpəl', 'a thing that illustrates a rule',
      '例子；实例', 'n:100', 5, 1, 'cet4', 1000, 900, ''
    );
  `);
  source.close();
  const store = createYomitanDictionaryStore({ dataDir: path.join(root, "library") });
  await store.initialize();
  t.after(async () => {
    store.close();
    await fs.rm(root, { recursive: true, force: true });
  });

  const item = await store.importEcdictSqlite(await fs.readFile(sourcePath), "stardict.db");
  assert.equal(item.kind, "ecdict-sqlite");
  assert.equal(item.termCount, 1);
  assert.match(item.archiveFile, /\.db$/);
  const [word] = store.enrichWords(
    [{ word: "example", dictionaryForm: "example", meaningsZh: ["模型释义"] }],
    "en",
  );
  assert.match(word.meaningsZh[0], /例子/);
  assert.equal(word.phonetic, "ɪɡˈzɑːmpəl");
  assert.match(word.partOfSpeech, /名词/);
  assert.match(word.partOfSpeech, /cet4/);
});

test("bundled dictionary import is idempotent and does not resurrect a user-deleted entry", async (t) => {
  const root = await fs.mkdtemp(path.join(os.tmpdir(), "dsh-bundled-dictionary-"));
  const sourceDir = path.join(root, "source");
  const libraryDir = path.join(root, "library");
  const markerPath = path.join(root, "state", "bundled-dictionaries.imported.json");
  const csv = [
    "id,word,sw,phonetic,definition,translation,pos,collins,oxford,tag,bnc,frq,exchange,detail,audio",
    "1,automatic,automatic,ˌɔːtəˈmætɪk,\"working by itself\",\"自动的\",adj:100,5,1,cet4,1000,900,,,",
  ].join("\n");
  await fs.mkdir(sourceDir, { recursive: true });
  await fs.writeFile(path.join(sourceDir, "ecdict.csv"), csv, "utf8");
  const store = createYomitanDictionaryStore({ dataDir: libraryDir });
  await store.initialize();
  t.after(async () => {
    store.close();
    await fs.rm(root, { recursive: true, force: true });
  });

  const options = {
    dictionaryStore: store,
    sourceDir,
    markerPath,
    names: ["ecdict.csv"],
    maxBytes: 1024 * 1024,
    logger: { info() {}, warn() {} },
  };
  const first = await translatorInternals.importBundledDictionaries(options);
  assert.deepEqual(first.imported, ["ecdict.csv"]);
  assert.equal(store.list().length, 1);
  assert.equal(store.list()[0].termCount, 1);

  const marker = JSON.parse(await fs.readFile(markerPath, "utf8"));
  marker.dictionaries["ecdict.csv"].deletedByUser = true;
  await fs.writeFile(markerPath, JSON.stringify(marker), "utf8");
  await store.remove(store.list()[0].id);
  assert.deepEqual(store.list(), []);
  const second = await translatorInternals.importBundledDictionaries(options);
  assert.deepEqual(second.imported, []);
  assert.deepEqual(second.skipped, ["ecdict.csv"]);
  assert.deepEqual(store.list(), []);
});

test("Yomitan import rejects non-Yomitan ZIP files", async (t) => {
  const root = await fs.mkdtemp(path.join(os.tmpdir(), "dsh-yomitan-invalid-"));
  const store = createYomitanDictionaryStore({ dataDir: root });
  await store.initialize();
  t.after(async () => {
    store.close();
    await fs.rm(root, { recursive: true, force: true });
  });

  const invalid = createStoredZip({ "README.md": "not a dictionary" });
  await assert.rejects(
    store.importArchive(invalid, "invalid.zip"),
    (error) => error.code === "INVALID_YOMITAN_DICTIONARY",
  );
  assert.deepEqual(store.list(), []);
});
