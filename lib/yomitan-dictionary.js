import { createHash } from "node:crypto";
import { promises as fs } from "node:fs";
import path from "node:path";
import { DatabaseSync } from "node:sqlite";
import { gunzipSync, inflateRawSync } from "node:zlib";

const ZIP_LOCAL_FILE = 0x04034b50;
const ZIP_CENTRAL_FILE = 0x02014b50;
const ZIP_END_OF_CENTRAL_DIRECTORY = 0x06054b50;
const DEFAULT_MAX_ARCHIVE_BYTES = 300 * 1024 * 1024;
const DEFAULT_MAX_UNCOMPRESSED_BYTES = 2 * 1024 * 1024 * 1024;
const MAX_DICTIONARIES = 32;
const SAFE_ID = /^[a-f0-9]{16,64}$/;

const ECDICT_POS_LABELS = new Map([
  ["n", "名词"],
  ["v", "动词"],
  ["adj", "形容词"],
  ["adv", "副词"],
  ["prep", "介词"],
  ["conj", "连词"],
  ["pron", "代词"],
  ["num", "数词"],
  ["art", "冠词"],
  ["int", "感叹词"],
  ["aux", "助动词"],
  ["abbr", "缩略语"],
  ["pref", "前缀"],
  ["suf", "后缀"],
]);

const POS_LABELS = new Map([
  ["n", "名词"],
  ["n-adv", "名词性副词"],
  ["n-suf", "名词后缀"],
  ["n-pref", "名词前缀"],
  ["pn", "代词"],
  ["adj-i", "一类形容词"],
  ["adj-ix", "い形容词"],
  ["adj-na", "二类形容词"],
  ["adj-no", "の形容词"],
  ["adj-pn", "连体词"],
  ["adj-f", "连体词"],
  ["adv", "副词"],
  ["adv-to", "と副词"],
  ["v1", "一段动词"],
  ["v1-s", "一段动词"],
  ["v5", "五段动词"],
  ["v5u", "五段动词"],
  ["v5k", "五段动词"],
  ["v5g", "五段动词"],
  ["v5s", "五段动词"],
  ["v5t", "五段动词"],
  ["v5n", "五段动词"],
  ["v5b", "五段动词"],
  ["v5m", "五段动词"],
  ["v5r", "五段动词"],
  ["vs", "サ变动词"],
  ["vs-i", "サ变动词"],
  ["vs-s", "サ变动词"],
  ["vk", "カ变动词"],
  ["vi", "自动词"],
  ["vt", "他动词"],
  ["aux", "助动词"],
  ["aux-v", "助动词"],
  ["aux-adj", "补助形容词"],
  ["prt", "助词"],
  ["conj", "连词"],
  ["cop", "系动词"],
  ["ctr", "量词"],
  ["exp", "惯用表达"],
  ["int", "感叹词"],
  ["pref", "前缀"],
  ["suf", "后缀"],
  ["num", "数词"],
  ["unc", "未分类词"],
  ["abbr", "缩略语"],
  ["arch", "古语"],
  ["dated", "旧语"],
  ["hon", "敬语"],
  ["hum", "谦语"],
  ["pol", "礼貌语"],
  ["sl", "俚语"],
  ["v", "动词"],
  ["adj", "形容词"],
  ["prep", "介词"],
  ["pron", "代词"],
  ["det", "限定词"],
  ["article", "冠词"],
  ["particle", "助词"],
]);

const ENGLISH_TAG_LABELS = new Map([
  ["verb", "动词"],
  ["noun", "名词"],
  ["adjective", "形容词"],
  ["adverb", "副词"],
  ["pronoun", "代词"],
  ["preposition", "介词"],
  ["conjunction", "连词"],
  ["interjection", "感叹词"],
  ["auxiliary", "助动词"],
  ["determiner", "限定词"],
  ["article", "冠词"],
  ["particle", "助词"],
]);

function cleanText(value, maximumLength = 20_000) {
  if (typeof value !== "string") return "";
  return value.replace(/\u0000/g, "").replace(/\r\n?/g, "\n").trim().slice(0, maximumLength);
}

function normalizeLookupText(value) {
  return cleanText(value, 1_000)
    .normalize("NFKC")
    .toLocaleLowerCase("en-US")
    .replace(/[^\p{L}\p{N}]+/gu, " ")
    .replace(/\s+/g, " ")
    .trim();
}

function compactLookupText(value) {
  return normalizeLookupText(value).replace(/\s+/g, "");
}

function dictionaryError(message, code, status = 400) {
  const error = new Error(message);
  error.code = code;
  error.status = status;
  return error;
}

function readZipEntries(buffer) {
  if (!Buffer.isBuffer(buffer) || buffer.length < 22) {
    throw dictionaryError("词典压缩包为空或格式不完整", "INVALID_DICTIONARY_ZIP");
  }
  const minimumOffset = Math.max(0, buffer.length - 0xffff - 22);
  let endOffset = -1;
  for (let offset = buffer.length - 22; offset >= minimumOffset; offset -= 1) {
    if (buffer.readUInt32LE(offset) === ZIP_END_OF_CENTRAL_DIRECTORY) {
      endOffset = offset;
      break;
    }
  }
  if (endOffset < 0) {
    throw dictionaryError("没有找到 ZIP 目录，请导入 Yomitan 词典压缩包", "INVALID_DICTIONARY_ZIP");
  }

  const diskNumber = buffer.readUInt16LE(endOffset + 4);
  const centralDisk = buffer.readUInt16LE(endOffset + 6);
  const entryCount = buffer.readUInt16LE(endOffset + 10);
  const centralSize = buffer.readUInt32LE(endOffset + 12);
  const centralOffset = buffer.readUInt32LE(endOffset + 16);
  if (diskNumber !== 0 || centralDisk !== 0) {
    throw dictionaryError("不支持分卷 ZIP 词典", "UNSUPPORTED_DICTIONARY_ZIP");
  }
  if (
    entryCount === 0xffff ||
    centralSize === 0xffffffff ||
    centralOffset === 0xffffffff
  ) {
    throw dictionaryError("暂不支持 ZIP64 词典，请换用标准 ZIP 版本", "UNSUPPORTED_DICTIONARY_ZIP");
  }
  if (centralOffset + centralSize > buffer.length) {
    throw dictionaryError("词典 ZIP 目录超出文件范围", "INVALID_DICTIONARY_ZIP");
  }

  const entries = [];
  let offset = centralOffset;
  for (let index = 0; index < entryCount; index += 1) {
    if (offset + 46 > buffer.length || buffer.readUInt32LE(offset) !== ZIP_CENTRAL_FILE) {
      throw dictionaryError("词典 ZIP 目录损坏", "INVALID_DICTIONARY_ZIP");
    }
    const flags = buffer.readUInt16LE(offset + 8);
    const compressionMethod = buffer.readUInt16LE(offset + 10);
    const compressedSize = buffer.readUInt32LE(offset + 20);
    const uncompressedSize = buffer.readUInt32LE(offset + 24);
    const fileNameLength = buffer.readUInt16LE(offset + 28);
    const extraLength = buffer.readUInt16LE(offset + 30);
    const commentLength = buffer.readUInt16LE(offset + 32);
    const localHeaderOffset = buffer.readUInt32LE(offset + 42);
    const fileNameStart = offset + 46;
    const fileNameEnd = fileNameStart + fileNameLength;
    if (fileNameEnd > buffer.length) {
      throw dictionaryError("词典 ZIP 文件名超出文件范围", "INVALID_DICTIONARY_ZIP");
    }
    const fileName = buffer
      .subarray(fileNameStart, fileNameEnd)
      .toString(flags & 0x0800 ? "utf8" : "latin1")
      .replace(/\\/g, "/");
    entries.push({
      fileName,
      baseName: fileName.split("/").at(-1),
      flags,
      compressionMethod,
      compressedSize,
      uncompressedSize,
      localHeaderOffset,
    });
    offset = fileNameEnd + extraLength + commentLength;
  }
  return entries;
}

function extractZipEntry(buffer, entry, maxEntryBytes) {
  if (entry.flags & 0x0001) {
    throw dictionaryError("不支持加密 ZIP 词典", "UNSUPPORTED_DICTIONARY_ZIP");
  }
  if (entry.uncompressedSize > maxEntryBytes) {
    throw dictionaryError("词典中的单个数据文件过大", "DICTIONARY_TOO_LARGE", 413);
  }
  const headerOffset = entry.localHeaderOffset;
  if (headerOffset + 30 > buffer.length || buffer.readUInt32LE(headerOffset) !== ZIP_LOCAL_FILE) {
    throw dictionaryError("词典 ZIP 数据头损坏", "INVALID_DICTIONARY_ZIP");
  }
  const fileNameLength = buffer.readUInt16LE(headerOffset + 26);
  const extraLength = buffer.readUInt16LE(headerOffset + 28);
  const dataStart = headerOffset + 30 + fileNameLength + extraLength;
  const dataEnd = dataStart + entry.compressedSize;
  if (dataEnd > buffer.length) {
    throw dictionaryError("词典 ZIP 数据超出文件范围", "INVALID_DICTIONARY_ZIP");
  }
  const compressed = buffer.subarray(dataStart, dataEnd);
  let data;
  if (entry.compressionMethod === 0) {
    data = compressed;
  } else if (entry.compressionMethod === 8) {
    data = inflateRawSync(compressed, { maxOutputLength: maxEntryBytes });
  } else {
    throw dictionaryError(
      `不支持的 ZIP 压缩方式：${entry.compressionMethod}`,
      "UNSUPPORTED_DICTIONARY_ZIP",
    );
  }
  if (data.length > maxEntryBytes) {
    throw dictionaryError("词典解压后的单个数据文件过大", "DICTIONARY_TOO_LARGE", 413);
  }
  if (data.length >= 2 && data[0] === 0x1f && data[1] === 0x8b) {
    data = gunzipSync(data, { maxOutputLength: maxEntryBytes });
  }
  return data;
}

function parseJsonBuffer(buffer, label) {
  let text;
  try {
    text = new TextDecoder("utf-8", { fatal: true }).decode(buffer).replace(/^\uFEFF/, "");
  } catch {
    throw dictionaryError(`${label} 不是有效 UTF-8`, "INVALID_DICTIONARY_DATA");
  }
  try {
    return JSON.parse(text);
  } catch {
    throw dictionaryError(`${label} 不是有效 JSON`, "INVALID_DICTIONARY_DATA");
  }
}

function structuredContentText(value) {
  if (typeof value === "string") return value;
  if (Array.isArray(value)) {
    return value.map((part) => structuredContentText(part)).filter(Boolean).join("");
  }
  if (!value || typeof value !== "object") return "";
  const tag = cleanText(value.tag, 40);
  if (tag === "br") return "\n";
  const orgTag = cleanText(value.data?.orgtag, 40).toLowerCase();
  if (tag === "div" && orgTag === "example") {
    const parts = Array.isArray(value.content)
      ? value.content.map((part) => structuredContentText(part).trim()).filter(Boolean)
      : [structuredContentText(value.content).trim()].filter(Boolean);
    return parts.length ? `\n${parts.join("\n")}` : "";
  }
  const content = structuredContentText(value.content);
  if (tag === "img") {
    return cleanText(value.title || value.description, 1_000);
  }
  if (tag === "li") return `${content.trim() ? `\n• ${content.trim()}` : ""}`;
  if (["div", "p", "tr", "table", "ol", "ul"].includes(tag)) {
    return content.trim() ? `\n${content.trim()}` : "";
  }
  if (tag === "rt") return content ? `（${content}）` : "";
  if (typeof value.text === "string") return value.text;
  return content;
}

function glossaryText(glossary) {
  if (!Array.isArray(glossary)) return "";
  const pieces = [];
  for (const item of glossary.slice(0, 30)) {
    let text = "";
    if (typeof item === "string") {
      text = item;
    } else if (item && typeof item === "object") {
      if (item.type === "text") text = cleanText(item.text, 12_000);
      else if (item.type === "structured-content") text = structuredContentText(item.content);
      else if (item.type === "image") text = cleanText(item.title || item.description, 1_000);
      else text = structuredContentText(item);
    }
    const normalized = cleanText(text, 12_000)
      .replace(/[ \t]+\n/g, "\n")
      .replace(/\n[ \t]+/g, "\n")
      .replace(/\n{3,}/g, "\n\n");
    if (normalized && !pieces.includes(normalized)) pieces.push(normalized);
  }
  return pieces.join("\n\n").slice(0, 8_000);
}

function parseTagLabels(tags, tagMap) {
  const labels = [];
  for (const rawTag of String(tags ?? "").split(/\s+/)) {
    const tag = cleanText(rawTag, 100);
    if (!tag) continue;
    let label = POS_LABELS.get(tag);
    const tagInfo = tagMap.get(tag);
    if (!label && tagInfo?.category === "partOfSpeech") {
      label = ENGLISH_TAG_LABELS.get(String(tagInfo.notes || "").toLowerCase())
        || cleanText(tagInfo.notes, 200);
    }
    if (label && !labels.includes(label)) labels.push(label);
  }
  return labels.slice(0, 4);
}

function inferTextLanguage(value) {
  const text = cleanText(value, 2_000);
  if (!text) return "unknown";
  if (/[\u3040-\u30ff]/u.test(text)) return "ja";
  if (/[\uac00-\ud7af]/u.test(text)) return "ko";
  if (/[\u4e00-\u9fff]/u.test(text)) return "zh";
  if (/[\u0400-\u04ff]/u.test(text)) return "ru";
  if (/[A-Za-z]/u.test(text)) return "en";
  return "unknown";
}

function normalizeLanguageCode(value) {
  const code = cleanText(value, 40).toLowerCase();
  const aliases = new Map([
    ["ja", "ja"],
    ["jpn", "ja"],
    ["japanese", "ja"],
    ["日语", "ja"],
    ["日文", "ja"],
    ["en", "en"],
    ["eng", "en"],
    ["english", "en"],
    ["英语", "en"],
    ["zh", "zh"],
    ["zho", "zh"],
    ["chinese", "zh"],
    ["中文", "zh"],
    ["ko", "ko"],
    ["korean", "ko"],
    ["韩语", "ko"],
  ]);
  return aliases.get(code) || (/^[a-z]{2,3}$/.test(code) ? code : "");
}

function inferDictionaryLanguage(terms) {
  const counts = new Map();
  for (const term of terms) {
    const language = inferTextLanguage(term);
    if (language === "unknown") continue;
    counts.set(language, (counts.get(language) || 0) + 1);
    if ([...counts.values()].reduce((sum, count) => sum + count, 0) >= 400) break;
  }
  const ranked = [...counts.entries()].sort((left, right) => right[1] - left[1]);
  if (!ranked.length) return "unknown";
  const total = ranked.reduce((sum, entry) => sum + entry[1], 0);
  if (ranked.length > 1 && ranked[1][1] / total >= 0.2) return "mixed";
  return ranked[0][0];
}

function collectTermBanks(buffer, entries, maxEntryBytes, readEntry = extractZipEntry) {
  const target = entries.find(
    (entry) => entry.baseName === "index.json" && !entry.fileName.includes("/"),
  );
  if (!target) {
    throw dictionaryError("压缩包里缺少 Yomitan 的 index.json", "INVALID_YOMITAN_DICTIONARY");
  }
  const index = parseJsonBuffer(
    readEntry(buffer, target, Math.min(maxEntryBytes, 2 * 1024 * 1024)),
    "index.json",
  );
  if (!index || typeof index !== "object" || Array.isArray(index)) {
    throw dictionaryError("Yomitan index.json 必须是对象", "INVALID_YOMITAN_DICTIONARY");
  }
  const title = cleanText(index.title, 300);
  const revision = cleanText(index.revision, 200);
  const format = Number(index.format ?? index.version);
  if (!title || !revision) {
    throw dictionaryError("词典 index.json 缺少 title 或 revision", "INVALID_YOMITAN_DICTIONARY");
  }
  if (![1, 2, 3].includes(format)) {
    throw dictionaryError("只支持 Yomitan 词典格式 1、2 或 3", "UNSUPPORTED_YOMITAN_FORMAT");
  }
  const termBanks = entries
    .filter((entry) => /^term_bank_\d+\.json(?:\.gz)?$/i.test(entry.baseName))
    .sort((left, right) => left.baseName.localeCompare(right.baseName, "en", { numeric: true }));
  if (!termBanks.length) {
    throw dictionaryError("压缩包里没有 term_bank 数据", "INVALID_YOMITAN_DICTIONARY");
  }
  return {
    index: {
      title,
      revision,
      format,
      author: cleanText(index.author, 500),
      url: cleanText(index.url, 2_000),
      description: cleanText(index.description, 4_000),
      attribution: cleanText(index.attribution, 4_000),
      sourceLanguage: normalizeLanguageCode(index.sourceLanguage),
    },
    termBanks,
  };
}

function buildTagMap(buffer, entries, maxEntryBytes, readEntry = extractZipEntry) {
  const tagMap = new Map();
  for (const entry of entries.filter((item) =>
    /^tag_bank_\d+\.json(?:\.gz)?$/i.test(item.baseName),
  )) {
    const data = parseJsonBuffer(readEntry(buffer, entry, maxEntryBytes), entry.baseName);
    if (!Array.isArray(data)) continue;
    for (const row of data) {
      if (!Array.isArray(row) || row.length < 5) continue;
      const tag = cleanText(row[0], 100);
      if (!tag) continue;
      tagMap.set(tag, {
        category: cleanText(row[1], 200),
        notes: cleanText(row[3], 1_000),
      });
    }
  }
  return tagMap;
}

function termRowsFromBank(data, tagMap) {
  if (!Array.isArray(data)) return [];
  const rows = [];
  for (const record of data) {
    if (!Array.isArray(record) || record.length < 8) continue;
    const term = cleanText(record[0], 1_000);
    const lookupKey = normalizeLookupText(term);
    if (!term || !lookupKey) continue;
    const reading = cleanText(record[1], 1_000);
    const definitionTags = cleanText(record[2], 2_000);
    const rules = cleanText(record[3], 2_000);
    const score = Number.isFinite(Number(record[4])) ? Number(record[4]) : 0;
    const glossary = glossaryText(record[5]);
    if (!glossary) continue;
    const sequence = Number.isInteger(record[6]) ? record[6] : 0;
    const termTags = cleanText(record[7], 2_000);
    const labels = parseTagLabels(`${definitionTags} ${rules}`, tagMap);
    rows.push({
      term,
      lookupKey,
      reading,
      partOfSpeech: labels.join(" · ").slice(0, 500),
      definitionTags,
      rules,
      termTags,
      score,
      glossary,
      sequence,
    });
  }
  return rows;
}

function* parseCsvRows(text, maximumRows) {
  const source = String(text ?? "").replace(/^\uFEFF/, "");
  let row = [];
  let field = "";
  let quoted = false;
  let rowCount = 0;
  for (let index = 0; index < source.length; index += 1) {
    const character = source[index];
    if (quoted) {
      if (character === '"') {
        if (source[index + 1] === '"') {
          field += '"';
          index += 1;
        } else {
          quoted = false;
        }
      } else {
        field += character;
      }
      continue;
    }
    if (character === '"' && field.length === 0) {
      quoted = true;
    } else if (character === ",") {
      row.push(field);
      field = "";
    } else if (character === "\n" || character === "\r") {
      if (character === "\r" && source[index + 1] === "\n") index += 1;
      row.push(field);
      field = "";
      if (row.some((value) => value !== "")) {
        yield row;
        rowCount += 1;
        if (maximumRows && rowCount >= maximumRows) return;
      }
      row = [];
    } else {
      field += character;
    }
  }
  if (field !== "" || row.length) {
    row.push(field);
    if (row.some((value) => value !== "")) yield row;
  }
}

function decodeEscapedLines(value, maximumLength = 8_000) {
  return cleanText(
    cleanText(value, maximumLength * 2)
      .replace(/\\r\\n|\\n|\\r/g, "\n")
      .replace(/<br\s*\/?>/gi, "\n"),
    maximumLength,
  );
}

function ecdictPartOfSpeech(pos, tags, translation = "", definition = "") {
  const labels = [];
  for (const part of String(pos ?? "").split("/")) {
    const code = part.split(":", 1)[0].trim().toLowerCase();
    const label = ECDICT_POS_LABELS.get(code);
    if (label && !labels.includes(label)) labels.push(label);
  }
  if (!labels.length) {
    const meaningText = `${translation}\n${definition}`;
    const aliases = [
      [/\b(?:vt|vi|v)\.\s*/i, "动词"],
      [/\bn\.\s*/i, "名词"],
      [/\b(?:adj|a)\.\s*/i, "形容词"],
      [/\b(?:adv|ad)\.\s*/i, "副词"],
      [/\bprep\.\s*/i, "介词"],
      [/\bconj\.\s*/i, "连词"],
      [/\bpron\.\s*/i, "代词"],
      [/\bnum\.\s*/i, "数词"],
      [/\b(?:art|int)\.\s*/i, "其他词性"],
    ];
    for (const [pattern, label] of aliases) {
      if (pattern.test(meaningText) && !labels.includes(label)) labels.push(label);
    }
  }
  const normalizedTags = cleanText(tags, 500);
  if (normalizedTags && /(?:cet|考研|toefl|ielts|gre|gk|zk)/i.test(normalizedTags)) {
    labels.push(normalizedTags);
  }
  return labels.join(" · ").slice(0, 500);
}

function ecdictScore(record) {
  const collins = Number(record.collins) || 0;
  const oxford = Number(record.oxford) || 0;
  const bnc = Number(record.bnc) || 0;
  const frequency = Number(record.frq) || 0;
  const rank = bnc > 0 ? bnc : frequency;
  return collins * 30 + oxford * 60 + (rank > 0 ? Math.max(0, 1_000 - Math.log10(rank) * 120) : 0);
}

function ecdictGlossary(record) {
  const translation = decodeEscapedLines(record.translation, 7_000);
  const definition = decodeEscapedLines(record.definition, 4_000);
  const sections = [];
  if (translation) sections.push(translation);
  if (definition) sections.push(`英文释义\n${definition}`);
  return sections.join("\n\n").slice(0, 8_000);
}

function ecdictRecordToRow(record) {
  const term = cleanText(record.word, 1_000);
  const lookupKey = normalizeLookupText(term);
  const glossary = ecdictGlossary(record);
  if (!term || !lookupKey || !glossary) return null;
  return {
    term,
    lookupKey,
    reading: cleanText(record.phonetic, 1_000),
    partOfSpeech: ecdictPartOfSpeech(
      record.pos,
      record.tag,
      record.translation,
      record.definition,
    ),
    definitionTags: cleanText(record.tag, 2_000),
    rules: cleanText(record.exchange, 2_000),
    termTags: "",
    score: ecdictScore(record),
    glossary,
    sequence: Number(record.id) || 0,
  };
}

function* iterateSqliteEcdictRows(sourcePath, maximumRows = 2_000_000) {
  const source = new DatabaseSync(sourcePath, { readOnly: true });
  try {
    const tables = source
      .prepare("SELECT name FROM sqlite_master WHERE type = 'table' AND name = 'stardict'")
      .all();
    if (!tables.length) {
      throw dictionaryError("SQLite 文件中没有 ECDICT 的 stardict 表", "INVALID_ECDICT_SQLITE");
    }
    const columns = new Set(
      source.prepare("PRAGMA table_info(stardict)").all().map((row) => row.name),
    );
    if (!columns.has("word")) {
      throw dictionaryError("ECDICT SQLite 缺少 word 字段", "INVALID_ECDICT_SQLITE");
    }
    const requested = [
      "id",
      "word",
      "phonetic",
      "definition",
      "translation",
      "pos",
      "collins",
      "oxford",
      "tag",
      "bnc",
      "frq",
      "exchange",
    ];
    const selected = requested.filter((name) => columns.has(name));
    const query = `SELECT ${selected.map((name) => `"${name}"`).join(", ")} FROM stardict`;
    let count = 0;
    for (const row of source.prepare(query).iterate()) {
      yield row;
      count += 1;
      if (count >= maximumRows) break;
    }
  } finally {
    source.close();
  }
}

export function createYomitanDictionaryStore(options = {}) {
  const dataDir = path.resolve(String(options.dataDir || ""));
  if (!dataDir) throw new Error("dictionary dataDir is required");
  const databasePath = path.join(dataDir, "dictionaries.sqlite3");
  const maxArchiveBytes = Number.isFinite(options.maxArchiveBytes)
    ? Math.min(Math.max(Math.floor(options.maxArchiveBytes), 1_024), DEFAULT_MAX_ARCHIVE_BYTES)
    : DEFAULT_MAX_ARCHIVE_BYTES;
  const maxUncompressedBytes = Number.isFinite(options.maxUncompressedBytes)
    ? Math.min(
        Math.max(Math.floor(options.maxUncompressedBytes), 1_024),
        DEFAULT_MAX_UNCOMPRESSED_BYTES,
      )
    : DEFAULT_MAX_UNCOMPRESSED_BYTES;
  const maxEntryBytes = Math.min(maxUncompressedBytes, 512 * 1024 * 1024);
  const logger = options.logger;
  let database = null;
  let disposed = false;

  function openDatabase() {
    if (disposed) throw dictionaryError("词典服务已经关闭", "DICTIONARY_CLOSED", 503);
    if (database) return database;
    database = new DatabaseSync(databasePath);
    database.exec(`
      PRAGMA journal_mode = WAL;
      PRAGMA synchronous = NORMAL;
      CREATE TABLE IF NOT EXISTS dictionaries (
        id TEXT PRIMARY KEY,
        title TEXT NOT NULL,
        revision TEXT NOT NULL,
        format INTEGER NOT NULL,
        kind TEXT NOT NULL DEFAULT 'yomitan',
        language TEXT NOT NULL DEFAULT 'unknown',
        author TEXT NOT NULL DEFAULT '',
        url TEXT NOT NULL DEFAULT '',
        description TEXT NOT NULL DEFAULT '',
        attribution TEXT NOT NULL DEFAULT '',
        source_name TEXT NOT NULL DEFAULT '',
        archive_file TEXT NOT NULL DEFAULT '',
        imported_at TEXT NOT NULL,
        term_count INTEGER NOT NULL DEFAULT 0,
        enabled INTEGER NOT NULL DEFAULT 1,
        priority INTEGER NOT NULL DEFAULT 0
      );
      CREATE TABLE IF NOT EXISTS terms (
        dictionary_id TEXT NOT NULL,
        term TEXT NOT NULL,
        lookup_key TEXT NOT NULL,
        reading TEXT NOT NULL DEFAULT '',
        part_of_speech TEXT NOT NULL DEFAULT '',
        definition_tags TEXT NOT NULL DEFAULT '',
        rules TEXT NOT NULL DEFAULT '',
        term_tags TEXT NOT NULL DEFAULT '',
        score REAL NOT NULL DEFAULT 0,
        glossary TEXT NOT NULL,
        sequence INTEGER NOT NULL DEFAULT 0
      );
      CREATE INDEX IF NOT EXISTS terms_lookup_key ON terms(lookup_key);
      CREATE INDEX IF NOT EXISTS terms_dictionary_id ON terms(dictionary_id);
    `);
    const dictionaryColumns = database
      .prepare("PRAGMA table_info(dictionaries)")
      .all()
      .map((row) => row.name);
    if (!dictionaryColumns.includes("archive_file")) {
      database.exec("ALTER TABLE dictionaries ADD COLUMN archive_file TEXT NOT NULL DEFAULT ''");
    }
    if (!dictionaryColumns.includes("kind")) {
      database.exec("ALTER TABLE dictionaries ADD COLUMN kind TEXT NOT NULL DEFAULT 'yomitan'");
    }
    return database;
  }

  async function initialize() {
    await fs.mkdir(dataDir, { recursive: true });
    openDatabase();
  }

  function list() {
    const db = openDatabase();
    return db
      .prepare(`
        SELECT id, title, revision, format, kind, language, author, url, description,
               attribution, source_name AS sourceName, archive_file AS archiveFile,
               imported_at AS importedAt, term_count AS termCount, enabled, priority
        FROM dictionaries
        ORDER BY priority DESC, imported_at DESC
      `)
      .all()
      .map((row) => ({
        ...row,
        enabled: row.enabled === 1,
      }));
  }

  async function importArchive(buffer, sourceName = "dictionary.zip") {
    if (!Buffer.isBuffer(buffer)) {
      throw dictionaryError("词典数据必须是二进制 ZIP", "INVALID_DICTIONARY_BODY");
    }
    if (buffer.length > maxArchiveBytes) {
      throw dictionaryError(
        `词典压缩包超过 ${Math.round(maxArchiveBytes / 1024 / 1024)} MB 限制`,
        "DICTIONARY_TOO_LARGE",
        413,
      );
    }
    const existing = list();
    if (existing.length >= MAX_DICTIONARIES) {
      throw dictionaryError(
        `最多导入 ${MAX_DICTIONARIES} 本词典，请先删除不用的词典`,
        "TOO_MANY_DICTIONARIES",
        409,
      );
    }
    const entries = readZipEntries(buffer);
    let extractedBytes = 0;
    const readEntry = (_sourceBuffer, entry, entryLimit) => {
      const data = extractZipEntry(buffer, entry, entryLimit);
      extractedBytes += data.length;
      if (extractedBytes > maxUncompressedBytes) {
        throw dictionaryError(
          "词典解压后过大，请换用精简版 Yomitan 词典",
          "DICTIONARY_TOO_LARGE",
          413,
        );
      }
      return data;
    };
    const { index, termBanks } = collectTermBanks(
      buffer,
      entries,
      maxEntryBytes,
      readEntry,
    );
    const tagMap = buildTagMap(buffer, entries, maxEntryBytes, readEntry);
    const id = createHash("sha256").update(buffer).digest("hex").slice(0, 24);
    const db = openDatabase();
    const previous = db
      .prepare("SELECT enabled, priority FROM dictionaries WHERE id = ?")
      .get(id);
    const nextPriority = previous?.priority
      ?? ((db.prepare("SELECT MAX(priority) AS value FROM dictionaries").get()?.value || 0) + 1);
    const importedAt = new Date().toISOString();
    const archiveFile = `${id}.zip`;
    const archivePath = path.join(dataDir, archiveFile);
    const archiveExisted = await fs
      .stat(archivePath)
      .then((stats) => stats.isFile())
      .catch(() => false);
    await fs.writeFile(archivePath, buffer, { mode: 0o600 });
    const sourceTerms = [];
    const insertTerm = db.prepare(`
      INSERT INTO terms (
        dictionary_id, term, lookup_key, reading, part_of_speech,
        definition_tags, rules, term_tags, score, glossary, sequence
      ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
    `);
    let termCount = 0;

    db.exec("BEGIN IMMEDIATE");
    try {
      db.prepare(`
        INSERT INTO dictionaries (
          id, title, revision, format, kind, language, author, url, description,
          attribution, source_name, archive_file, imported_at, term_count, enabled, priority
        ) VALUES (?, ?, ?, ?, 'yomitan', 'unknown', ?, ?, ?, ?, ?, ?, ?, 0, ?, ?)
        ON CONFLICT(id) DO UPDATE SET
          title = excluded.title,
          revision = excluded.revision,
          format = excluded.format,
          kind = excluded.kind,
          author = excluded.author,
          url = excluded.url,
          description = excluded.description,
          attribution = excluded.attribution,
          source_name = excluded.source_name,
          archive_file = excluded.archive_file,
          imported_at = excluded.imported_at,
          term_count = 0
      `).run(
        id,
        index.title,
        index.revision,
        index.format,
        index.author,
        index.url,
        index.description,
        index.attribution,
        cleanText(sourceName, 500),
        archiveFile,
        importedAt,
        previous ? previous.enabled : 1,
        nextPriority,
      );
      db.prepare("DELETE FROM terms WHERE dictionary_id = ?").run(id);
      for (const bank of termBanks) {
        const data = parseJsonBuffer(readEntry(buffer, bank, maxEntryBytes), bank.baseName);
        for (const row of termRowsFromBank(data, tagMap)) {
          insertTerm.run(
            id,
            row.term,
            row.lookupKey,
            row.reading,
            row.partOfSpeech,
            row.definitionTags,
            row.rules,
            row.termTags,
            row.score,
            row.glossary,
            row.sequence,
          );
          termCount += 1;
          if (sourceTerms.length < 400) sourceTerms.push(row.term);
        }
      }
      if (termCount === 0) {
        throw dictionaryError("词典中没有可用的词条", "EMPTY_YOMITAN_DICTIONARY");
      }
      const language = index.sourceLanguage || inferDictionaryLanguage(sourceTerms);
      db.prepare(
        "UPDATE dictionaries SET term_count = ?, language = ? WHERE id = ?",
      ).run(termCount, language, id);
      db.exec("COMMIT");
    } catch (error) {
      try {
        db.exec("ROLLBACK");
      } catch {
        // Preserve the original import failure.
      }
      if (!archiveExisted) await fs.unlink(archivePath).catch(() => {});
      throw error;
    }
    try {
      db.exec("PRAGMA wal_checkpoint(TRUNCATE)");
    } catch (error) {
      logger?.warn?.(
        `dsh-screenshot-translator: dictionary WAL checkpoint failed: ${cleanText(error?.message ?? error, 2_000)}`,
      );
    }
    logger?.info?.(
      `dsh-screenshot-translator: imported Yomitan dictionary ${index.title} (${termCount} entries).`,
    );
    return list().find((entry) => entry.id === id);
  }

  async function importEcdictRows(kind, buffer, sourceName, extension, rowFactory) {
    if (buffer.length > maxArchiveBytes) {
      throw dictionaryError(
        `词典文件超过 ${Math.round(maxArchiveBytes / 1024 / 1024)} MB 限制`,
        "DICTIONARY_TOO_LARGE",
        413,
      );
    }
    const existing = list();
    if (existing.length >= MAX_DICTIONARIES) {
      throw dictionaryError(
        `最多导入 ${MAX_DICTIONARIES} 本词典，请先删除不用的词典`,
        "TOO_MANY_DICTIONARIES",
        409,
      );
    }
    const id = createHash("sha256").update(buffer).digest("hex").slice(0, 24);
    const archiveFile = `${id}${extension}`;
    const archivePath = path.join(dataDir, archiveFile);
    const archiveExisted = await fs
      .stat(archivePath)
      .then((stats) => stats.isFile())
      .catch(() => false);
    await fs.writeFile(archivePath, buffer, { mode: 0o600 });
    const db = openDatabase();
    const previous = db
      .prepare("SELECT enabled, priority FROM dictionaries WHERE id = ?")
      .get(id);
    const nextPriority = previous?.priority
      ?? ((db.prepare("SELECT MAX(priority) AS value FROM dictionaries").get()?.value || 0) + 1);
    const importedAt = new Date().toISOString();
    const insertTerm = db.prepare(`
      INSERT INTO terms (
        dictionary_id, term, lookup_key, reading, part_of_speech,
        definition_tags, rules, term_tags, score, glossary, sequence
      ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
    `);
    let termCount = 0;

    db.exec("BEGIN IMMEDIATE");
    try {
      db.prepare(`
        INSERT INTO dictionaries (
          id, title, revision, format, kind, language, author, url, description,
          attribution, source_name, archive_file, imported_at, term_count, enabled, priority
        ) VALUES (?, ?, ?, 0, ?, 'en', ?, ?, ?, ?, ?, ?, ?, 0, ?, ?)
        ON CONFLICT(id) DO UPDATE SET
          title = excluded.title,
          revision = excluded.revision,
          format = excluded.format,
          kind = excluded.kind,
          author = excluded.author,
          url = excluded.url,
          description = excluded.description,
          attribution = excluded.attribution,
          source_name = excluded.source_name,
          archive_file = excluded.archive_file,
          imported_at = excluded.imported_at,
          term_count = 0
      `).run(
        id,
        kind === "ecdict-sqlite" ? "ECDICT (SQLite)" : "ECDICT",
        cleanText(sourceName, 300) || importedAt,
        kind,
        "skywind3000",
        "https://github.com/skywind3000/ECDICT",
        "Free English-to-Chinese dictionary database with phonetics, definitions, translations, and word forms.",
        "MIT License · ECDICT contributors",
        cleanText(sourceName, 500),
        archiveFile,
        importedAt,
        previous ? previous.enabled : 1,
        nextPriority,
      );
      for (const record of rowFactory()) {
        const row = ecdictRecordToRow(record);
        if (!row) continue;
        insertTerm.run(
          id,
          row.term,
          row.lookupKey,
          row.reading,
          row.partOfSpeech,
          row.definitionTags,
          row.rules,
          row.termTags,
          row.score,
          row.glossary,
          row.sequence,
        );
        termCount += 1;
      }
      if (termCount === 0) {
        throw dictionaryError("ECDICT 文件中没有可用词条", "EMPTY_ECDICT_DICTIONARY");
      }
      db.prepare("UPDATE dictionaries SET term_count = ? WHERE id = ?").run(termCount, id);
      db.exec("COMMIT");
    } catch (error) {
      try {
        db.exec("ROLLBACK");
      } catch {
        // Preserve the original import failure.
      }
      if (!archiveExisted) await fs.unlink(archivePath).catch(() => {});
      throw error;
    }
    try {
      db.exec("PRAGMA wal_checkpoint(TRUNCATE)");
    } catch (error) {
      logger?.warn?.(
        `dsh-screenshot-translator: dictionary WAL checkpoint failed: ${cleanText(error?.message ?? error, 2_000)}`,
      );
    }
    logger?.info?.(
      `dsh-screenshot-translator: imported ECDICT dictionary ${sourceName} (${termCount} entries).`,
    );
    return list().find((entry) => entry.id === id);
  }

  async function importEcdictCsv(buffer, sourceName = "ecdict.csv") {
    let text;
    try {
      text = new TextDecoder("utf-8", { fatal: true }).decode(buffer).replace(/^\uFEFF/, "");
    } catch {
      throw dictionaryError("ECDICT CSV 不是有效 UTF-8", "INVALID_ECDICT_CSV");
    }
    const rows = parseCsvRows(text, 2_500_000);
    const headerRow = rows.next();
    if (headerRow.done) {
      throw dictionaryError("ECDICT CSV 为空", "INVALID_ECDICT_CSV");
    }
    const headers = headerRow.value.map((value) => cleanText(value, 100).toLowerCase());
    const headerIndex = new Map(headers.map((name, index) => [name, index]));
    if (!headerIndex.has("word") ||
      (!headerIndex.has("translation") && !headerIndex.has("definition"))) {
      throw dictionaryError(
        "ECDICT CSV 必须包含 word，以及 translation 或 definition 字段",
        "INVALID_ECDICT_CSV",
      );
    }
    function* records() {
      for (const values of rows) {
        const record = {};
        for (const [name, index] of headerIndex) record[name] = values[index] ?? "";
        yield record;
      }
    }
    return importEcdictRows("ecdict-csv", buffer, sourceName, ".csv", records);
  }

  async function importEcdictSqlite(buffer, sourceName = "stardict.db") {
    const tempPath = path.join(
      dataDir,
      `.ecdict-${process.pid}-${Date.now()}-${Math.random().toString(16).slice(2)}.db`,
    );
    await fs.writeFile(tempPath, buffer, { mode: 0o600 });
    try {
      const extension = path.extname(sourceName).toLowerCase() === ".db" ? ".db" : ".sqlite3";
      return await importEcdictRows(
        "ecdict-sqlite",
        buffer,
        sourceName,
        extension,
        () => iterateSqliteEcdictRows(tempPath),
      );
    } finally {
      await fs.unlink(tempPath).catch(() => {});
    }
  }

  async function importFile(buffer, sourceName = "dictionary.bin") {
    if (!Buffer.isBuffer(buffer) || buffer.length === 0) {
      throw dictionaryError("词典文件为空", "INVALID_DICTIONARY_BODY");
    }
    if (buffer.length >= 4 && buffer.readUInt32LE(0) === ZIP_LOCAL_FILE) {
      return importArchive(buffer, sourceName);
    }
    if (buffer.subarray(0, 16).toString("ascii") === "SQLite format 3\u0000") {
      return importEcdictSqlite(buffer, sourceName);
    }
    return importEcdictCsv(buffer, sourceName);
  }

  async function setEnabled(id, enabled) {
    const normalizedId = cleanText(id, 80);
    if (!SAFE_ID.test(normalizedId)) {
      throw dictionaryError("词典 id 无效", "INVALID_DICTIONARY_ID");
    }
    const db = openDatabase();
    const result = db
      .prepare("UPDATE dictionaries SET enabled = ? WHERE id = ?")
      .run(enabled ? 1 : 0, normalizedId);
    if (Number(result.changes) === 0) {
      throw dictionaryError("词典不存在", "DICTIONARY_NOT_FOUND", 404);
    }
    return list().find((entry) => entry.id === normalizedId);
  }

  async function setAllEnabled(enabled) {
    const db = openDatabase();
    db.prepare("UPDATE dictionaries SET enabled = ?").run(enabled ? 1 : 0);
    return list();
  }

  async function remove(id) {
    const normalizedId = cleanText(id, 80);
    if (!SAFE_ID.test(normalizedId)) {
      throw dictionaryError("词典 id 无效", "INVALID_DICTIONARY_ID");
    }
    const db = openDatabase();
    const existing = db
      .prepare("SELECT archive_file AS archiveFile FROM dictionaries WHERE id = ?")
      .get(normalizedId);
    if (!existing) {
      throw dictionaryError("词典不存在", "DICTIONARY_NOT_FOUND", 404);
    }
    const archiveFile = cleanText(existing.archiveFile, 300);
    const archivePath = archiveFile ? path.join(dataDir, path.basename(archiveFile)) : "";
    const quarantinePath = archivePath
      ? path.join(
          dataDir,
          `.${path.basename(archivePath)}.deleting-${process.pid}-${Date.now()}`,
        )
      : "";
    let quarantined = false;
    if (archivePath) {
      try {
        await fs.rename(archivePath, quarantinePath);
        quarantined = true;
      } catch (error) {
        if (error?.code !== "ENOENT") {
          throw dictionaryError(
            `无法移除词库文件：${cleanText(error?.message ?? error, 2_000)}`,
            "DICTIONARY_FILE_DELETE_FAILED",
            500,
          );
        }
      }
    }
    db.exec("BEGIN IMMEDIATE");
    try {
      db.prepare("DELETE FROM terms WHERE dictionary_id = ?").run(normalizedId);
      const result = db.prepare("DELETE FROM dictionaries WHERE id = ?").run(normalizedId);
      if (Number(result.changes) === 0) {
        throw dictionaryError("词典不存在", "DICTIONARY_NOT_FOUND", 404);
      }
      db.exec("COMMIT");
    } catch (error) {
      try {
        db.exec("ROLLBACK");
      } catch {
        // Preserve the original deletion failure.
      }
      if (quarantined) await fs.rename(quarantinePath, archivePath).catch(() => {});
      throw error;
    }
    if (quarantined) {
      try {
        await fs.unlink(quarantinePath);
      } catch (error) {
        logger?.warn?.(
          `dsh-screenshot-translator: dictionary index was removed but its quarantined file remains: ${cleanText(error?.message ?? error, 2_000)}`,
        );
      }
    }
    return true;
  }

  function lookupKeysForWord(entry) {
    const keys = [];
    for (const candidate of [entry.dictionaryForm, entry.word, entry.reading]) {
      const key = normalizeLookupText(candidate);
      if (key && !keys.includes(key)) keys.push(key);
    }
    return keys;
  }

  function enrichWords(words, sourceLanguage = "unknown") {
    if (!Array.isArray(words) || words.length === 0) return Array.isArray(words) ? words : [];
    const db = openDatabase();
    const statement = db.prepare(`
      SELECT d.id AS dictionaryId, d.title, d.revision, d.attribution,
             t.term, t.reading, t.part_of_speech AS partOfSpeech,
             t.glossary, t.score
      FROM terms t
      JOIN dictionaries d ON d.id = t.dictionary_id
      WHERE t.lookup_key = ?
        AND d.enabled = 1
        AND (? = 'unknown' OR d.language = ? OR d.language = 'unknown' OR d.language = 'mixed')
      ORDER BY d.priority DESC, d.enabled DESC, t.score DESC
      LIMIT 12
    `);
    return words.map((entry) => {
      if (!entry || typeof entry !== "object") return entry;
      let rows = [];
      for (const key of lookupKeysForWord(entry)) {
        rows = statement.all(key, sourceLanguage, sourceLanguage);
        if (rows.length) break;
      }
      if (!rows.length) return entry;
      const requestedReading = normalizeLookupText(entry.phonetic);
      const orderedRows = [...rows].sort((left, right) => {
        if (!requestedReading) return 0;
        const leftMatches = normalizeLookupText(left.reading) === requestedReading ? 1 : 0;
        const rightMatches = normalizeLookupText(right.reading) === requestedReading ? 1 : 0;
        return rightMatches - leftMatches;
      });
      const definitions = [];
      const sourceNames = [];
      const sourceAttributions = [];
      const sourceIds = new Set();
      const partOfSpeechLabels = [];
      let reading = "";
      for (const row of orderedRows) {
        const definition = cleanText(row.glossary, 24_000);
        if (definition && !definitions.includes(definition)) definitions.push(definition);
        const sourceName = cleanText(row.title, 300);
        const sourceAttribution = cleanText(row.attribution, 800);
        if (!sourceIds.has(row.dictionaryId)) {
          sourceIds.add(row.dictionaryId);
          if (sourceName && !sourceNames.includes(sourceName)) sourceNames.push(sourceName);
          if (sourceAttribution && !sourceAttributions.includes(sourceAttribution)) {
            sourceAttributions.push(sourceAttribution);
          }
        }
        if (!reading) reading = cleanText(row.reading, 300);
        for (const label of cleanText(row.partOfSpeech, 300).split(" · ")) {
          if (label && !partOfSpeechLabels.includes(label)) partOfSpeechLabels.push(label);
        }
      }
      if (!definitions.length) return entry;
      const modelMeanings = Array.isArray(entry.meaningsZh)
        ? entry.meaningsZh.filter(Boolean).slice(0, 20)
        : [];
      return {
        ...entry,
        meaningsZh: definitions.slice(0, 20),
        modelMeaningsZh: modelMeanings,
        dictionarySource: sourceNames.join("、").slice(0, 2_000),
        dictionaryAttribution: sourceAttributions.join("、").slice(0, 2_000),
        dictionaryHeadword: cleanText(orderedRows[0].term, 300),
        dictionaryReading: cleanText(orderedRows[0].reading, 300),
        phonetic: cleanText(entry.phonetic, 300) || reading,
        partOfSpeech: partOfSpeechLabels.join(" · ").slice(0, 500)
          || cleanText(entry.partOfSpeech, 300),
      };
    });
  }

  function close() {
    if (disposed) return;
    disposed = true;
    try {
      database?.close();
    } finally {
      database = null;
    }
  }

  return {
    initialize,
    list,
    importArchive,
    importEcdictCsv,
    importEcdictSqlite,
    importFile,
    setEnabled,
    setAllEnabled,
    remove,
    enrichWords,
    close,
    databasePath,
    maxArchiveBytes,
  };
}

export const createDictionaryStore = createYomitanDictionaryStore;

export const __yomitanDictionaryTest = {
  readZipEntries,
  extractZipEntry,
  glossaryText,
  normalizeLookupText,
  inferTextLanguage,
  parseCsvRows,
  ecdictPartOfSpeech,
};

export { compactLookupText, normalizeLookupText };
