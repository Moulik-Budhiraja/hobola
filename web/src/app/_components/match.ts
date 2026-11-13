// How search matches text, shared by the server, which finds the notes and
// lines, and the browser, which marks the words in what comes back. A query
// word matches any word that starts with it, in any case.

const letter = /[\p{L}\p{N}]/u;

/** The words of a query: runs of letters and digits, lowercased, each once. */
export function queryWords(query: string) {
  const words = query
    .toLowerCase()
    .split(/[^\p{L}\p{N}]+/u)
    .filter(Boolean);
  return [...new Set(words)].slice(0, 8);
}

/**
 * Where a word starts in lowercased text: 2 when a whole word is the query
 * word, 1 when one only starts with it, 0 when none does.
 */
export function wordMatch(lower: string, word: string) {
  let best = 0;
  for (
    let at = lower.indexOf(word);
    at !== -1;
    at = lower.indexOf(word, at + 1)
  ) {
    if (at > 0 && letter.test(lower[at - 1]!)) continue;
    const after = lower[at + word.length];
    if (after === undefined || !letter.test(after)) return 2;
    best = 1;
  }
  return best;
}

/** The words in a text that start with a query word, as [start, end) pairs in order. */
export function matchRanges(text: string, words: string[]) {
  const ranges: [number, number][] = [];
  if (words.length === 0) return ranges;
  const escaped = words.map((w) => w.replace(/[.*+?^${}()|[\]\\]/g, "\\$&"));
  const pattern = new RegExp(
    `(?<![\\p{L}\\p{N}])(?:${escaped.join("|")})[\\p{L}\\p{N}]*`,
    "giu",
  );
  for (const match of text.matchAll(pattern)) {
    ranges.push([match.index, match.index + match[0].length]);
  }
  return ranges;
}
