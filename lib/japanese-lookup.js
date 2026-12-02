const WORD_LIKE_PATTERN = /[\p{L}\p{N}]/u;
const MAX_LOOKUP_WINDOW_LENGTH = 16;
const MAX_LOOKUP_FORMS = 24;

const AUXILIARY_REWRITES = [
  ["ませんでした", ""],
  ["ませんでしたら", ""],
  ["なかった", ""],
  ["なくて", ""],
  ["ないで", ""],
  ["たかった", "たい"],
  ["たくなかった", "たい"],
  ["ています", "て"],
  ["でいます", "で"],
  ["ていました", "て"],
  ["でいました", "で"],
  ["ている", "て"],
  ["でいる", "で"],
  ["ていた", "て"],
  ["でいた", "で"],
  ["ておく", "て"],
  ["でおく", "で"],
  ["てしまう", "て"],
  ["でしまう", "で"],
  ["ちゃう", "て"],
  ["じゃう", "で"],
  ["られます", "られる"],
  ["させます", "させる"],
  ["れます", "れる"],
  ["せます", "せる"],
  ["ます", ""],
  ["ました", ""],
  ["ませ", ""],
  ["ない", ""],
  ["ずに", ""],
  ["ず", ""],
  ["たい", ""],
  ["れる", ""],
  ["られる", ""],
  ["せる", ""],
  ["させる", ""],
  ["た", ""],
  ["て", ""],
  ["で", ""],
];

const GODAN_ENDINGS = ["う", "く", "ぐ", "す", "つ", "ぬ", "ぶ", "む", "る"];
const KANA_ROW_TO_U = new Map([
  ["あ", "う"],
  ["い", "う"],
  ["う", "う"],
  ["え", "う"],
  ["お", "う"],
  ["か", "く"],
  ["き", "く"],
  ["け", "く"],
  ["こ", "く"],
  ["が", "ぐ"],
  ["ぎ", "ぐ"],
  ["げ", "ぐ"],
  ["ご", "ぐ"],
  ["さ", "す"],
  ["し", "す"],
  ["せ", "す"],
  ["そ", "す"],
  ["た", "つ"],
  ["ち", "つ"],
  ["て", "つ"],
  ["と", "つ"],
  ["な", "ぬ"],
  ["に", "ぬ"],
  ["ね", "ぬ"],
  ["の", "ぬ"],
  ["ば", "ぶ"],
  ["び", "ぶ"],
  ["べ", "ぶ"],
  ["ぼ", "ぶ"],
  ["ま", "む"],
  ["み", "む"],
  ["め", "む"],
  ["も", "む"],
  ["ら", "る"],
  ["り", "る"],
  ["れ", "る"],
  ["ろ", "る"],
  ["わ", "う"],
]);
const E_ROW_KANA = new Set("えけげせぜてでねへべぺめれ");

function addCandidate(candidates, value) {
  const text = String(value || "").normalize("NFKC").trim();
  if (text && text.length <= MAX_LOOKUP_WINDOW_LENGTH && !candidates.has(text)) {
    candidates.add(text);
  }
}

function addTerminalCandidates(candidates, base) {
  addCandidate(candidates, base);
  if (!base) return;

  if (base.endsWith("っ")) {
    const stem = base.slice(0, -1);
    addCandidate(candidates, `${stem}う`);
    addCandidate(candidates, `${stem}つ`);
    addCandidate(candidates, `${stem}る`);
  }
  if (base.endsWith("かっ") || base.endsWith("がっ")) {
    addCandidate(candidates, `${base.slice(0, -1)}い`);
  }
  if (base.endsWith("く")) {
    addCandidate(candidates, `${base.slice(0, -1)}い`);
  }
  if (base.endsWith("けれ")) {
    addCandidate(candidates, `${base.slice(0, -2)}い`);
  }
  if (base.endsWith("さ")) {
    addCandidate(candidates, `${base.slice(0, -1)}い`);
  }

  const finalCharacter = base.at(-1);
  const uRow = KANA_ROW_TO_U.get(finalCharacter);
  if (uRow) {
    addCandidate(candidates, `${base.slice(0, -1)}${uRow}`);
  }
  if (E_ROW_KANA.has(finalCharacter)) {
    addCandidate(candidates, `${base}る`);
  }
  if (/[\p{Script=Han}]/u.test(finalCharacter)) {
    for (const ending of GODAN_ENDINGS) {
      addCandidate(candidates, `${base}${ending}`);
    }
  }
}

export function japaneseLookupForms(value) {
  const input = String(value || "").normalize("NFKC").trim();
  const candidates = new Set();
  if (!input) return [];
  addCandidate(candidates, input);

  const queue = [{ text: input, depth: 0 }];
  const visited = new Set([input]);
  while (queue.length && candidates.size < MAX_LOOKUP_FORMS) {
    const current = queue.shift();
    if (!current || current.depth >= 4) continue;
    for (const [suffix, replacement] of AUXILIARY_REWRITES) {
      if (!current.text.endsWith(suffix)) continue;
      const next = `${current.text.slice(0, -suffix.length)}${replacement}`;
      if (!next || visited.has(next)) continue;
      visited.add(next);
      addCandidate(candidates, next);
      queue.push({ text: next, depth: current.depth + 1 });
      if (candidates.size >= MAX_LOOKUP_FORMS) break;
    }
  }

  for (const candidate of [...candidates]) {
    addTerminalCandidates(candidates, candidate);
    if (candidates.size >= MAX_LOOKUP_FORMS) break;
  }
  return [...candidates].slice(0, MAX_LOOKUP_FORMS);
}

export function segmentJapaneseText(value) {
  const text = String(value || "");
  if (!text) return [];
  if (typeof Intl !== "undefined" && typeof Intl.Segmenter === "function") {
    const segmenter = new Intl.Segmenter("ja", { granularity: "word" });
    return [...segmenter.segment(text)]
      .filter((entry) => entry.isWordLike && WORD_LIKE_PATTERN.test(entry.segment))
      .map((entry) => ({
        text: entry.segment,
        start: entry.index,
        end: entry.index + entry.segment.length,
      }));
  }

  const segments = [];
  const pattern = /[\p{L}\p{N}]+/gu;
  for (const match of text.matchAll(pattern)) {
    segments.push({
      text: match[0],
      start: match.index,
      end: match.index + match[0].length,
    });
  }
  return segments;
}

export function buildJapaneseLookupCandidates(text, maxCandidates = 6_000) {
  const source = String(text || "");
  const segments = segmentJapaneseText(source);
  const candidates = [];
  const seen = new Set();
  for (let index = 0; index < segments.length; index += 1) {
    for (let width = 1; width <= 3 && index + width <= segments.length; width += 1) {
      const first = segments[index];
      const last = segments[index + width - 1];
      const surface = source.slice(first.start, last.end);
      if (!surface || surface.length > MAX_LOOKUP_WINDOW_LENGTH) break;
      for (const form of japaneseLookupForms(surface)) {
        const key = `${surface}\u0000${form}`;
        if (seen.has(key)) continue;
        seen.add(key);
        candidates.push({
          word: surface,
          dictionaryForm: form,
          phonetic: "",
          partOfSpeech: "",
          meaningsZh: [],
        });
        if (candidates.length >= maxCandidates) return candidates;
      }
    }
  }
  return candidates;
}
