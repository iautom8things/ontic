// The phone's panel under a finger (ontic.web.threads.req.panel_swipe). The server draws one tab at a
// time, so what moves is a picture of it: a copy of the open sheet, and beside it one of the tab that
// comes, as it was when they left it or as it waits in the page. The tab itself changes under the two, and
// they fade once it is there.
//
// A picture never outlives its panel. A clock of its own takes it away when no sheet is open, and a
// second after the finger's last move in any case, whatever the movement is waiting for.

const LONGEST_MS = 1000, CLOCK_MS = 40
const SHEETS = "#thread-workbench, .o-inspector"

const seen = el => !!el?.checkVisibility?.({visibilityProperty: true})
// A copy of a sheet is no sheet, or it would keep itself.
const openSheet = () => [...document.querySelectorAll(SHEETS)].find(el => !el.closest(".o-slide") && el.dataset.state === "open" && !el.inert && seen(el) && seen(rowOf(el)))
const rowOf = sheet => sheet.querySelector(".o-phone-tabs")
const litIn = row => row?.querySelector("[aria-checked=true]")

// A copy is inert, and nothing in it goes by a name the page looks for. An id keeps its end, by which
// app.css styles some of them. What is hidden or plays by itself stays out.
const copyOf = sheet => {
  const copy = sheet.cloneNode(true)
  const fields = [...sheet.querySelectorAll("textarea, input, select")].map(el => el.value)
  copy.querySelectorAll("textarea, input, select").forEach((el, n) => { el.value = fields[n] })
  // A picture that is not loaded leaves the sign of its kind in its tile, and not a broken one.
  const pictures = [...sheet.querySelectorAll("img")].map(el => el.complete && el.naturalWidth > 0)
  copy.querySelectorAll("img").forEach((el, n) => { if (!pictures[n]) el.remove() })
  for (const el of copy.querySelectorAll("[hidden], script, audio")) el.remove()
  for (const el of copy.querySelectorAll("iframe, video")) el.replaceWith(Object.assign(document.createElement("div"), {className: el.className}))
  for (const el of [copy, ...copy.querySelectorAll("[id], [name]")]) {
    if (el.id) el.id = "was-" + el.id
    el.removeAttribute("name")
  }
  // LiveView finds what it draws by these in the whole document, and would draw a copy too.
  for (const name of ["data-phx-view", "data-phx-component", "data-phx-id", "data-phx-ref-src", "phx-hook"]) {
    copy.removeAttribute(name)
    for (const el of copy.querySelectorAll(`[${name}]`)) el.removeAttribute(name)
  }
  // A new element starts at its top.
  const scrolls = [...sheet.querySelectorAll("[id]")].filter(el => el.scrollTop > 0).map(el => [el.id, el.scrollTop])
  return {copy, scrolls}
}

// A tab they did not see yet. Artifacts wait in the page closed, and the workbench has the list of
// Decisions in it, hidden. Logs are read as they open, so lines stand for them.
const aheadOf = tab => {
  const value = tab.dataset.value, sheet = value === "artifacts" && document.getElementById("artifacts-sheet")
  if (sheet) {
    const page = copyOf(sheet)
    page.copy.dataset.state = "open"
    return page
  }
  const list = value === "decisions" && document.querySelector("#decisions-ahead > div")
  const copy = list ? copyOf(list).copy : document.createElement("div")
  if (!list) {
    copy.className = "o-slide-lines"
    copy.append(...Array.from({length: 8}, () => document.createElement("i")))
  }
  return {copy, scrolls: [], flat: true}
}

export const panelSlide = () => {
  let live = null
  const left = new Map(), keyOf = value => location.pathname + " " + value

  const place = (page, sheet, top) => {
    const el = document.createElement("div")
    const {left: x, top: y, width, height} = sheet.getBoundingClientRect()
    if (!page.flat) Object.assign(page.copy.style, {
      position: "absolute", inset: "auto", left: x + "px", top: y - top + "px", width: width + "px", height: height + "px", maxHeight: "none", translate: "none"
    })
    el.inert = true
    el.append(page.copy)
    live.stage.append(el)
    for (const [id, at] of page.scrolls) {
      const inner = page.copy.querySelector("#was-" + CSS.escape(id))
      if (inner) inner.scrollTop = at
    }
    return el
  }

  // A finger that began on it still sends its moves from there, so it leaves the page a little later.
  const drop = () => {
    const stage = live?.stage
    clearInterval(live?.clock)
    live = null
    if (!stage) return
    stage.hidden = true
    setTimeout(() => stage.remove(), LONGEST_MS)
  }
  const touched = () => { live.at = performance.now() }
  const watch = () => { if (live && (!openSheet() || performance.now() - live.at > LONGEST_MS)) drop() }

  // The tab is there once the server answered the tap on it.
  const there = () => {
    const sheet = openSheet(), {tab, pressed} = live
    return !!sheet && litIn(rowOf(sheet))?.dataset.value === tab && !(pressed?.isConnected && pressed.classList.contains("phx-click-loading"))
  }

  const stage = sheet => {
    const row = rowOf(sheet), top = row.getBoundingClientRect().bottom, el = document.createElement("div")
    el.className = "o-slide layer-sheet"
    el.ariaHidden = "true"
    Object.assign(el.style, {top: top + "px", height: innerHeight - top + "px"})
    document.body.append(el)
    live = {stage: el, top, tab: litIn(row)?.dataset.value, at: performance.now(), clock: setInterval(watch, CLOCK_MS)}
    left.set(keyOf(live.tab), copyOf(sheet))
    live.page = place(left.get(keyOf(live.tab)), sheet, top)
  }

  const keep = value => {
    const sheet = !live && openSheet()
    if (sheet && litIn(rowOf(sheet))?.dataset.value === value) left.set(keyOf(value), copyOf(sheet))
  }

  const settled = () => Promise.all(live.stage.getAnimations({subtree: true}).map(a => a.finished.catch(() => {})))

  const land = async () => {
    const mine = live, turn = mine.turn = {}, over = () => live !== mine || mine.turn !== turn
    await settled()
    mine.rests = mine.turn === turn
    // The movement is over. Left on, WebKit shows its first frame once more as the tab comes.
    if (mine.rests) delete mine.stage.dataset.settles
    while (!over() && !there()) await new Promise(requestAnimationFrame)
    if (over()) return
    for (const [id, at] of left.get(keyOf(mine.tab))?.scrolls || []) {
      const el = document.getElementById(id)
      if (el && el.scrollTop === 0) el.scrollTop = at
    }
    mine.stage.dataset.leaves = ""
    await settled()
    if (!over()) drop()
  }

  return {
    // Whether `target` is the tab that is still on its way.
    over: target => !!live?.stage.contains(target),
    open: openSheet,
    start: (next, by) => {
      const sheet = openSheet()
      if (!sheet) return drop()
      // The tab itself is there already, so the finger moves that and not what stood for it.
      if (live?.rests && there()) drop()
      if (!live) stage(sheet)
      touched()
      live.turn = {}
      live.rests = false
      live.next?.remove()
      delete live.stage.dataset.leaves
      delete live.stage.dataset.settles
      live.by = by
      live.next = next && place(left.get(keyOf(next.dataset.value)) || aheadOf(next), sheet, live.top)
      if (live.next) live.next.style.translate = by * 100 + "%"
    },
    // With no tab that way it gives way a little.
    move: x => {
      if (!live) return
      touched()
      const at = live.next ? (live.by > 0 ? Math.min(0, x) : Math.max(0, x)) : x / 5
      live.page.style.translate = at + "px"
      if (live.next) live.next.style.translate = `calc(${live.by * 100}% + ${at}px)`
    },
    // On to the next tab, or back.
    end: next => {
      if (!live) return
      touched()
      getComputedStyle(live.page).translate
      live.stage.dataset.settles = ""
      const on = next && live.next, [stays, goes] = on ? [live.next, live.page] : [live.page, live.next]
      stays.style.translate = "0px"
      if (goes) goes.style.translate = (on ? -live.by : live.by) * 100 + "%"
      live.page = stays
      live.next = goes
      if (on) {
        // The answer to the swipe before this one can have drawn the row anew.
        const row = rowOf(openSheet() || document)
        next = row?.querySelector(`[data-value="${next.dataset.value}"]`) || next
        // Drawing the tab takes longer than a frame, so the answer waits until the movement is over.
        liveSocket.asyncTransition(settled())
        live.tab = next.dataset.value
        live.pressed = next
        next.click()
      }
      land()
    },
    keep,
    drop: () => { drop(); left.clear() }
  }
}
