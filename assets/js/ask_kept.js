// The questions kept in sight, for the pill OnticWeb.AskPill draws on every page
// (ontic.web.shell.req.ask_kept). They stand in localStorage, so they outlive a reload and
// every tab has them. The connect sends them, as open_trees.js does.
//
// The question of the ask window comes along by itself when its page is left before the
// answer was seen. A press on a link closes the window first, so the window counts as left
// with the page when both happen in the same moment.
const KEY = "ontic:kept", MOST = 5, MOMENT = 1500
// Names of the page's parts hold in this document only (ink.js).
const DOCUMENT = performance.timeOrigin
const page = () => location.pathname + location.search

export const keptQuestions = () => {
  try {
    const list = JSON.parse(localStorage.getItem(KEY) || "[]")
    return Array.isArray(list) ? list.filter(one => one?.id).slice(0, MOST) : []
  } catch { return [] }
}
const write = list => {
  try { localStorage.setItem(KEY, JSON.stringify(list.slice(0, MOST))) } catch { /* storage full or blocked */ }
}
const tellPill = () => window.dispatchEvent(new CustomEvent("ontic:kept"))

// The question in the window, with the page it was asked on.
let asked = null, closing = 0, press = {at: 0, link: false}

const keep = entry => {
  const list = keptQuestions(), was = list.find(one => one.id === entry.id) || (asked?.id === entry.id ? asked : {url: page(), doc: DOCUMENT})
  write([{...was, ...entry, url: was.url, doc: was.doc}, ...list.filter(one => one.id !== entry.id)])
}

// Whether the question was asked about the page that is open now.
export const here = id => {
  const one = keptQuestions().find(one => one.id === id)
  return one?.doc === DOCUMENT && one.url === page()
}

const on = (name, act) => window.addEventListener("phx:" + name, e => act(e.detail))
on("ask:asked", entry => {
  clearTimeout(closing)
  asked = {...(asked?.id === entry.id ? asked : {url: page(), doc: DOCUMENT}), ...entry}
})
on("ask:over", ({id}) => { if (asked?.id === id) asked = null })
on("ask:closed", () => {
  if (!asked) return
  if (!press.link || Date.now() - press.at > MOMENT) return void (asked = null)
  asked.closed = true
  closing = setTimeout(() => { asked = null }, MOMENT)
})
on("ask:kept", keep)
on("ask:dropped", ({id}) => write(keptQuestions().filter(one => one.id !== id)))

document.addEventListener("pointerdown", e => {
  press = {at: Date.now(), link: !!e.target.closest?.("a[href], [data-phx-link], [phx-click]") && !e.target.closest(".o-sheet")}
}, true)

function left(to) {
  if (!asked) return false
  const {closed, path, ...entry} = asked
  asked = null
  // Its own thread shows the answer.
  if (to && path && new URL(to, location.href).pathname === path) return false
  keep(entry)
  return true
}
window.addEventListener("phx:page-loading-start", ({detail}) => {
  if (detail?.kind === "redirect") left(detail.to)
  // The connection broke, such as at a restart. The page comes back without its window.
  if (detail?.kind === "error") left()
  // The page stays and shows something else, and the window with it unless a link closed it.
  if (detail?.kind === "patch" && asked?.closed && left(detail.to)) tellPill()
})
window.addEventListener("pagehide", () => left())
window.addEventListener("storage", e => { if (e.key === KEY) tellPill() })
