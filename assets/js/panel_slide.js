// The phone's panel under a finger (ontic.web.threads.req.panel_swipe). The server draws one tab at a
// time, so what moves is a picture of it: a copy of the open sheet, and beside it one of the tab that
// comes, as it was when they left it, or its name alone. The tab itself changes under the two, and
// they fade once it is there.

const LONGEST_MS = 3000
const SHEETS = "#thread-workbench, .o-inspector"

const seen = el => !!el?.checkVisibility?.({visibilityProperty: true})
const openSheet = () => [...document.querySelectorAll(SHEETS)].find(el => !el.inert && seen(el) && seen(rowOf(el)))
const rowOf = sheet => sheet.querySelector(".o-phone-tabs")
const litIn = row => row?.querySelector("[aria-checked=true]")

// A copy is inert, and nothing in it goes by a name the page looks for. An id keeps its end, by which
// app.css styles some of them. What is hidden or plays by itself stays out.
const copyOf = sheet => {
  const copy = sheet.cloneNode(true)
  const fields = [...sheet.querySelectorAll("textarea, input, select")].map(el => el.value)
  copy.querySelectorAll("textarea, input, select").forEach((el, n) => { el.value = fields[n] })
  for (const el of copy.querySelectorAll("[hidden], script, audio")) el.remove()
  for (const el of copy.querySelectorAll("iframe, video")) el.replaceWith(Object.assign(document.createElement("div"), {className: el.className}))
  for (const el of [copy, ...copy.querySelectorAll("[id], [name]")]) {
    if (el.id) el.id = "was-" + el.id
    el.removeAttribute("name")
  }
  // A new element starts at its top.
  const scrolls = [...sheet.querySelectorAll("[id]")].filter(el => el.scrollTop > 0).map(el => [el.id, el.scrollTop])
  return {copy, scrolls}
}

const nameOf = tab => {
  const copy = document.createElement("p")
  copy.textContent = tab.title.split(".")[0]
  return {copy, scrolls: [], name: true}
}

export const panelSlide = () => {
  let live = null
  const left = new Map(), keyOf = value => location.pathname + " " + value

  const place = (page, sheet, top) => {
    const el = document.createElement("div")
    const {left: x, top: y, width, height} = sheet.getBoundingClientRect()
    if (!page.name) Object.assign(page.copy.style, {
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
    live = null
    if (!stage) return
    stage.hidden = true
    setTimeout(() => stage.remove(), LONGEST_MS)
  }

  const stage = sheet => {
    const row = rowOf(sheet), top = row.getBoundingClientRect().bottom, el = document.createElement("div")
    el.className = "o-slide layer-sheet"
    el.ariaHidden = "true"
    Object.assign(el.style, {top: top + "px", height: innerHeight - top + "px"})
    document.body.append(el)
    live = {stage: el, top, tab: litIn(row).dataset.value}
    left.set(keyOf(live.tab), copyOf(sheet))
    live.page = place(left.get(keyOf(live.tab)), sheet, top)
  }

  const keep = value => {
    const sheet = !live && openSheet()
    if (sheet && litIn(rowOf(sheet))?.dataset.value === value) left.set(keyOf(value), copyOf(sheet))
  }

  const settled = () => Promise.all(live.stage.getAnimations({subtree: true}).map(a => a.finished.catch(() => {})))

  // The tab is there once the server answered the tap on it.
  const land = async pressed => {
    const mine = live, turn = mine.turn = {}, from = performance.now()
    await settled()
    const there = () => {
      const row = openSheet() && rowOf(openSheet())
      return litIn(row)?.dataset.value === mine.tab && !(pressed?.isConnected && pressed.classList.contains("phx-click-loading"))
    }
    while (live === mine && mine.turn === turn && !there() && performance.now() - from < LONGEST_MS) await new Promise(requestAnimationFrame)
    if (live !== mine || mine.turn !== turn) return
    for (const [id, at] of left.get(keyOf(mine.tab))?.scrolls || []) {
      const el = document.getElementById(id)
      if (el && el.scrollTop === 0) el.scrollTop = at
    }
    mine.stage.dataset.leaves = ""
    await settled()
    if (live === mine && mine.turn === turn) drop()
  }

  return {
    // Whether `target` is the tab that is still on its way.
    over: target => !!live?.stage.contains(target),
    open: openSheet,
    start: (next, by) => {
      const sheet = openSheet()
      if (!sheet) return
      if (!live) stage(sheet)
      live.turn = {}
      live.next?.remove()
      delete live.stage.dataset.leaves
      delete live.stage.dataset.settles
      live.by = by
      live.next = next && place(left.get(keyOf(next.dataset.value)) || nameOf(next), sheet, live.top)
      if (live.next) live.next.style.translate = by * 100 + "%"
    },
    // With no tab that way it gives way a little.
    move: x => {
      if (!live) return
      const at = live.next ? (live.by > 0 ? Math.min(0, x) : Math.max(0, x)) : x / 5
      live.page.style.translate = at + "px"
      if (live.next) live.next.style.translate = `calc(${live.by * 100}% + ${at}px)`
    },
    // On to the next tab, or back.
    end: next => {
      if (!live) return
      getComputedStyle(live.page).translate
      live.stage.dataset.settles = ""
      const on = next && live.next, [stays, goes] = on ? [live.next, live.page] : [live.page, live.next]
      stays.style.translate = "0px"
      if (goes) goes.style.translate = (on ? -live.by : live.by) * 100 + "%"
      live.page = stays
      live.next = goes
      if (on) live.tab = next.dataset.value
      if (on) next.click()
      land(on ? next : null)
    },
    keep,
    drop: () => { drop(); left.clear() }
  }
}
