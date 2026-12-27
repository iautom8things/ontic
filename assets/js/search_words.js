// The rule of search in the browser, as Ontic.Search.Words has it: each word they
// typed is a word of the text or the start of one, in any order.
const RUN = /[\p{L}\p{N}][\p{L}\p{N}\p{M}]*/gu

// Each word as {start, whole}. Older Safari knows no lookbehind, so the first
// group of a match is the character before it.
const parse = query => {
  const words = query.trim().split(/\s+/).map(word => word.match(RUN)).filter(Boolean)
  if (!words.length) {
    const text = query.trim().replace(/[.*+?^${}()|[\]\\/]/g, "\\$&")
    return text ? [{start: "()" + text, whole: "()" + text}] : []
  }
  return words.map(runs => {
    const start = "(^|[^\\p{L}\\p{N}\\p{M}])" + runs.join("[^\\p{L}\\p{N}]+")
    return {start, whole: start + "(?![\\p{L}\\p{N}\\p{M}])"}
  })
}

// How a text holds the query: 2 with each word whole, 1 when one only starts a
// word, 0 when one is missing. A blank query is in no text.
export const holder = query => {
  const words = parse(query)
  const all = kind => words.map(word => new RegExp(word[kind], "iu"))
  const [whole, start] = [all("whole"), all("start")]
  const holds = (regexes, text) => regexes.length > 0 && regexes.every(regex => regex.test(text))
  return text => holds(whole, text) ? 2 : holds(start, text) ? 1 : 0
}

// The places in `text` where a word of the query stands, as [from, to].
export const places = (text, query) =>
  parse(query).flatMap(({start}) => [...text.matchAll(new RegExp(start, "giu"))]
    .map(match => [match.index + match[1].length, match.index + match[0].length]))
