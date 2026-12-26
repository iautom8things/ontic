// The bar beside text they select on any page (OnticWeb.PageSnap,
// ontic.web.shell.req.selection_comment): Comment opens the annotator on the
// words alone, and in a thread's message Quote adds them to the composer
// (ontic.web.threads.req.selection_quote).
const MESSAGE = "#entries [data-entry=agent], #entries [data-entry=you]"
const NEVER = "input, textarea, select, [contenteditable], [data-snap-ui], [role=menu]"
const GAP = 8
const up = (node, selector) => (node?.nodeType === 1 ? node : node?.parentElement)?.closest(selector)

// A selection that ends at the start of the next line holds none of it.
const holds = (range, line) => {
  const part = document.createRange()
  part.selectNodeContents(line)
  if (range.compareBoundaryPoints(Range.START_TO_START, part) > 0) part.setStart(range.startContainer, range.startOffset)
  if (range.compareBoundaryPoints(Range.END_TO_END, part) < 0) part.setEnd(range.endContainer, range.endOffset)
  return part.toString() !== ""
}

// The whole lines of a diff or a shown file they selected in.
const code = range => {
  const box = up(range.commonAncestorContainer, "[data-diff-path], [data-file]")
  if (!box) return null
  if (box.dataset.diffPath) {
    const lines = [...box.querySelectorAll(":is([data-kind=add], [data-kind=del], [data-kind=ctx])")].filter(line => holds(range, line))
    const side = lines.every(line => line.dataset.kind === "del") ? "old" : "new"
    const numbers = lines.map(line => parseInt(line.querySelector(`[data-gutter=${side}]`)?.textContent)).filter(Boolean)
    if (!numbers.length) return null
    const sign = {add: "+", del: "-", ctx: " "}
    return {kind: "diff_line", path: box.dataset.diffPath, side, from: numbers[0], to: numbers.at(-1),
      body: lines.map(line => sign[line.dataset.kind] + line.lastElementChild.textContent).join("\n")}
  }
  const all = [...box.querySelectorAll("code > .l")], lines = all.filter(line => holds(range, line))
  if (!lines.length) return null
  const from = Number(box.dataset.from) + all.indexOf(lines[0])
  return {kind: "diff_line", path: box.querySelector("[data-path]").textContent, side: "new", from, to: from + lines.length - 1,
    body: lines.map(line => " " + line.textContent.replace(/\n$/, "")).join("\n")}
}

// What they selected, as the composer's chip carries it.
const chip = ({range, text, entry}, title) => {
  const lines = code(range)
  if (lines) return lines
  const you = entry?.dataset.entry === "you"
  const author = you ? "You" : entry && document.getElementById("dock-band")?.dataset.quoteAuthor
  return {kind: "quote", label: author && author !== title ? `${author} in ${title}` : title, by: you ? "owner" : "agent",
    ref: location.pathname + location.search, body: text}
}

export const selectionBar = (bar, {title, comment, off, signal}) => {
  const quote = bar.querySelector("[data-selection-quote]")
  let current = null, over = false, frame = null
  const picked = () => {
    const selection = document.getSelection()
    if (off() || !selection || selection.isCollapsed || !selection.rangeCount) return null
    const range = selection.getRangeAt(0), text = selection.toString().trim()
    if (!text || up(range.startContainer, NEVER) || up(range.endContainer, NEVER)) return null
    const entry = up(range.startContainer, MESSAGE)
    return {range, text, entry: entry === up(range.endContainer, MESSAGE) ? entry : null}
  }
  const hide = () => {
    current = null
    if (!bar.hidden) bar.hidden = true
  }
  const place = () => {
    frame = null
    const now = picked()
    if (!now && over && current) return
    if (!now) return hide()
    current = now
    quote.hidden = !now.entry || !document.getElementById("dock-band")?.dataset.quoteAuthor
    const box = now.range.getBoundingClientRect()
    bar.hidden = false
    const {offsetWidth: w, offsetHeight: h} = bar
    const touch = matchMedia("(pointer: coarse)").matches
    let top = touch || box.top - h - GAP < GAP ? box.bottom + GAP : box.top - h - GAP
    top = Math.max(GAP, Math.min(top, innerHeight - h - GAP))
    const left = Math.max(GAP, Math.min(box.left + box.width / 2 - w / 2, innerWidth - w - GAP))
    bar.style.transform = `translate(${Math.round(left)}px, ${Math.round(top)}px)`
  }
  const queue = () => { frame ||= requestAnimationFrame(place) }
  document.addEventListener("selectionchange", queue, {signal})
  // Any scroller moves the words, a sheet's too.
  document.addEventListener("scroll", () => { if (!bar.hidden) queue() }, {signal, passive: true, capture: true})
  // A press on the bar can clear the selection before the click lands, so it
  // keeps what it holds while the pointer is on it.
  bar.addEventListener("pointerover", () => { over = true }, {signal})
  bar.addEventListener("pointerout", () => { over = false }, {signal})
  bar.addEventListener("click", e => {
    const button = e.target.closest("button")
    if (!button || !current) return
    const {text, entry} = current
    if (button === quote) {
      window.dispatchEvent(new CustomEvent("ontic:quote", {detail: {body: text, by: entry.dataset.entry === "you" ? "owner" : "agent"}}))
    } else comment(chip(current, title()))
    document.getSelection()?.removeAllRanges()
    over = false
    hide()
  }, {signal})
}
