// Ink over a page or widget in a sandboxed frame (ontic.web.shell.req.ask_artifact). The page
// cannot look into the frame, so the review bridge in it (priv/parts/bridge.js) names the
// pieces of text in view, and then says where one of them stands. The loop is drawn here, over
// the frame. The question, the answer and its words never go in, only the numbers of parts.
//
// The widget's own scripts share the bridge's document, so all that comes out is a stranger's:
// it is checked and cut here, and a box ends at the edges of the frame. A page that lies gets a
// wrong loop over itself.
const MOST = 40, LONG = 160, WAIT = 500
const lines = new WeakMap()
const number = n => Number.isInteger(n) && n > 0 && n < 1e6

// The parts a frame names, as [number, text].
export function readParts(items) {
  const read = [], seen = new Set()
  for (const item of Array.isArray(items) ? items.slice(0, MOST) : []) {
    const [n, said] = Array.isArray(item) ? item : []
    if (!number(n) || seen.has(n) || typeof said !== "string") continue
    const text = said.slice(0, LONG * 4).replace(/[\s\p{C}]+/gu, " ").trim().slice(0, LONG)
    if (!text) continue
    seen.add(n)
    read.push([n, text])
  }
  return read
}

// Where they stand in the frame, by number. Only those that were asked for count.
export function readBoxes(boxes, asked) {
  const read = new Map()
  for (const item of Array.isArray(boxes) ? boxes.slice(0, MOST) : []) {
    const [n, at] = Array.isArray(item) ? item : []
    if (!asked.has(n)) continue
    read.set(n, Array.isArray(at) && at.length === 4 && at.every(Number.isFinite) ? at : null)
  }
  return read
}

// A box of the frame on the page, no larger than the frame, or null when none of it shows.
export function placed(at, frame) {
  if (!at) return null
  const left = Math.max(frame.left, frame.left + at[0]), top = Math.max(frame.top, frame.top + at[1])
  const right = Math.min(frame.right, frame.left + at[2]), bottom = Math.min(frame.bottom, frame.top + at[3])
  if (right - left <= 1 || bottom - top <= 1) return null
  return {left, top, right, bottom, width: right - left, height: bottom - top}
}

// .WidgetFrame holds the frame's private line and passes on what comes over it.
export const joined = (frame, post) => lines.set(frame, {post, asked: new Set(), boxes: new Map(), answer: null})
export const left = frame => { lines.get(frame)?.answer?.([]); lines.delete(frame) }
export function heard(frame, {type, items, boxes}) {
  const line = lines.get(frame)
  if (!line) return
  if (type === "parts") line.answer?.(readParts(items))
  if (type === "boxes") line.boxes = readBoxes(boxes, line.asked)
}

// The parts between two heights of the frame. One that does not answer has none.
export function partsIn(frame, top, bottom) {
  const line = lines.get(frame)
  if (!line) return Promise.resolve([])
  return new Promise(done => {
    const timer = setTimeout(() => line.answer?.([]), WAIT)
    line.answer = parts => { clearTimeout(timer); line.answer = null; done(parts) }
    line.post({type: "parts", top: Math.round(top), bottom: Math.round(bottom)})
  })
}

// Where a part stands now. The first call asks, and the frame tells from then on.
export function boxIn(frame, n) {
  const line = frame.isConnected && lines.get(frame)
  if (!line) return null
  if (!line.asked.has(n)) {
    line.asked.add(n)
    line.post({type: "watch", parts: [...line.asked]})
  }
  return placed(line.boxes.get(n), frame.getBoundingClientRect())
}

// No mark stands on it any more.
export function rest(frame) {
  const line = lines.get(frame)
  if (!line?.asked.size) return
  line.asked.clear()
  line.boxes.clear()
  line.post({type: "watch", parts: []})
}
