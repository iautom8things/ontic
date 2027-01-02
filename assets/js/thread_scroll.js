import {pushAside} from "./push_aside.js"
import {setWords} from "./set_words.js"
const NEAR = 8
const PILL_SHOW_DELAY_MS = 150
const SAVE_DELAY_MS = 1000
const COL_GUARD_MS = 250
const SCROLL_KEY = "ontic:scroll:"
const MESSAGE = "[data-entry=you], [data-entry=sent], [data-entry=agent], [data-entry=system][data-helper]"
// A helper's brief is drawn as a prompt too, with who sent it.
const SENT = "[data-entry=you]:not(:has([data-from]))"
// How many older pages Last turn may load.
const HUNT_PAGES = 12
const HUNT_MS = 20000
// How many it may load to find the row they read, and for how long.
const SEEK_PAGES = 5
const SEEK_MS = 3000
// How near the button for the page before may come until it is read: the way of one fast
// flick, so they do not reach it while the page is on its way. The next one may follow this
// long after their last move up, so a page they do not scroll reads nothing.
const EARLIER_PX = 4200
const UPWARD_MS = 1000
// Blank room over the first row while older messages are still to come. What loads in a
// swipe takes its place, so a row of swipes meets no top before the page stands.
const ROOM_PX = 200000
// They still scroll this long after the last scroll event, since a busy page sends them
// late. The page stands once it has not moved for STAND_MS, which is longer than the pauses
// between the last pixels of a flick. A finger or a click stops the page, so two frames tell.
const MOVING_MS = 500
const STAND_MS = 400
const HALT_MS = 32
// A finger that drags sends moves. When its row is gone from the page, its end is not heard.
const DRAG_MS = 3000
const UP = ["ArrowUp", "PageUp", "Home"]
const DOWN = ["ArrowDown", "PageDown", "End", " "]
const FIELD = "input, textarea, select, [contenteditable]"
const WIDGET = "button, a[href], summary, [role=button], [role^=menuitem], [role=switch], [role=tab], [role=option]"
const BLOCK = "p, li, pre, blockquote, table, h1, h2, h3, h4, h5, h6"
// Called before LiveView changes an element. The page shows another thread from here on, also when
// the connection came back on one. The server emptied the list, so what is left is of the last one.
export const leaveThread = (from, to) => {
  if (from.id !== "thread-body" || from.dataset.thread === to.dataset.thread) return
  const next = new Set(Array.from(to.querySelector("#entries")?.children || [], row => row.id))
  for (const row of [...from.querySelector("#entries")?.children || []]) if (!next.has(row.id)) row.remove()
}
const still = () => matchMedia("(prefers-reduced-motion: reduce)").matches
export const ThreadScroll = {
  mounted() {
    const s = this.scroller = document.getElementById("main") || document.scrollingElement
    this.col = document.getElementById("thread-col")
    this.spacer = document.getElementById("thread-end")
    this.lead = document.getElementById("thread-space")
    this.thread = this.el.dataset.thread
    this.place = this.placeKey()
    this.top = this.el.dataset.top === "true"
    this.earlier = this.el.dataset.earlier
    this.historySeq = this.el.dataset.historySeq
    this.last = s.scrollTop
    this.size = null
    // Whether the page had another height since its last scroll.
    this.resized = false
    this.colWidth = this.col?.offsetWidth || 0
    this.colGuardUntil = 0
    this.colAnchor = null
    this.userScrolledUp = false
    this.restoreGuardUntil = 0
    this.restoring = false
    // A restored place they have not touched yet.
    this.placed = false
    // Older pages this visit loaded, and the place it still loads them for.
    this.pages = 0
    this.seeking = null
    this.pillShowTimer = null
    this.scrollMemory = new Map()
    // The newest row they have had in view, its id and those before it, and how many
    // messages came below it. The first new row wears the divider (marked).
    this.newest = null
    this.tail = []
    this.unread = 0
    this.marked = null
    // The row they saw last is older than the page, so what is stored of it stays
    // until they move.
    this.gapped = false
    // So is that row while a linked machine has not answered.
    this.waits = false
    this.wasOlder = false
    // Their own last message on the page, looked up again once rows come or go.
    this.sent = undefined
    this.hunt = null
    this.seen = new Set()
    this.ro = new ResizeObserver(entries => this.changed(entries))
    this.rowSizes = new ResizeObserver(() => this.holdAbove())
    this.sized = new Set()
    // Where the rows stood that must not move, and the paragraphs of the message the header cuts.
    this.stood = null
    this.cut = null
    this.owed = 0
    this.finger = 0
    this.swipedAt = 0
    this.earlierIO = typeof IntersectionObserver !== "undefined"
      ? new IntersectionObserver(entries => this.onEarlierIntersect(entries), {
          root: s === document.scrollingElement ? null : s,
          rootMargin: EARLIER_PX + "px 0px 0px 0px"
        })
      : null
    this.observedEarlier = null
    // Why nothing may follow now, the card that stays in place, and how high the dock was
    // when a press on a card stopped following.
    this.locks = new Set()
    this.card = null
    this.paused = null
    this.sends = new Set()
    this.mo = new MutationObserver(records => {
      const ids = []
      for (const record of records) {
        if (record.target.id !== "entries") continue
        for (const node of record.removedNodes) {
          if (node.dataset?.prEntry && !document.getElementById(node.id)) ids.push(node.dataset.prEntry)
        }
      }
      if (ids.length) pushAside("pr_entries_removed", {
        ids, thread: this.el.dataset.thread, history: Number(this.el.dataset.historySeq)
      })
      this.sent = undefined
      this.markRows()
      this.watchRows()
      this.watch()
      this.watchEarlier()
      this.drawPill()
    })
    this.mo.observe(this.el.querySelector("#entries"), {childList: true})
    // A patch keeps the marks (assets/js/app.js), and a row can change its kind in one.
    this.marks = new MutationObserver(() => this.markRows())
    this.marks.observe(this.el.querySelector("#entries"), {
      subtree: true, attributeFilter: ["data-row", "data-copy-row", "data-last-row", "data-newest-copy"]
    })
    this.markRows()
    this.mo.observe(this.el, {childList: true})
    this.mo.observe(document.getElementById("thread-earlier"), {childList: true})
    for (const parent of [this.el.closest("#thread"), s]) {
      if (parent) this.mo.observe(parent, {childList: true})
    }
    const scroll = () => {
      if (this.owed && s.scrollTop <= 0) this.payShift()
      this.bounds()
      const down = s.scrollTop > this.last
      const up = s.scrollTop < this.last
      // A flick runs on long after the finger left, and it still wants the page before.
      if ((up || down) && this.swiping()) {
        this.swipedAt = Date.now()
        if (up) this.upwardAt = this.swipedAt
      }
      const size = s.scrollHeight + " " + s.clientHeight
      // At the end the browser pulls a page that got shorter in. `last` keeps the place
      // from before for changed(). The page's own moves leave `last` at the new place.
      const pulled = up && size !== this.size && this.gap() < 1
      if ((up || down) && !pulled) this.scrolledAt = Date.now()
      this.drawPill()
      if (!pulled) this.last = s.scrollTop
      if (up && !this.restoring && this.mode === "free" && Date.now() >= this.restoreGuardUntil) {
        this.userScrolledUp = true
      }
      // The keyboard's focus scrolls too, with no wheel, touch or key of its own. A page
      // as tall as before did not move by itself, so they went up. One that got lower and
      // as tall again, as when the keyboard opens and closes at once, did.
      if (up && size === this.size && !this.resized && this.follows() && !this.gliding && !this.restoring && this.gap() > NEAR) {
        this.userScrolledUp = true
        this.release()
      }
      this.size = size
      this.resized = false
      if (up && !pulled && this.blank()) this.room()
      const readerDown = down && !this.gliding && (this.dragging || this.down > Date.now())
      s.dispatchEvent(new CustomEvent("thread:scroll", {detail: {readerDown}}))
      if (this.gliding) {
        if (this.gap() <= 1) this.stopGlide()
        else this.armSettle()
      }
      // What grew above since the last look moves the page first. This runs ahead of the
      // observer, and to note the new places here would hide the growth from it.
      this.holdAbove()
      // One look at the page serves all that keep a place.
      const place = !this.follows() && !this.restoring && this.measure()
      if (place) {
        this.colAnchor = place.anchor
        this.saveScroll(place)
      }
      if (this.readingEarlier) this.earlierAnchor = place ? place.anchor : this.visibleAnchor()
      if (down && this.mode !== "end" && (this.dragging || this.down > Date.now()) && this.gap() <= NEAR) this.follow()
    }
    const upward = () => {
      this.userScrolledUp = true
      this.paused = null
      // Each turn of the wheel comes here. The scroll after it keeps the place.
      if (this.mode === "end") this.release()
      else this.down = 0
      this.upwardAt = this.pushedAt = Date.now()
      if (!this.owed && this.blank(this.lead) !== this.above()) this.awaitStand()
      this.readEarlier()
    }
    const wheel = e => {
      if (e.ctrlKey || e.shiftKey || Math.abs(e.deltaY) <= Math.abs(e.deltaX) || this.aside(e.target)) return
      this.swipedAt = Date.now()
      if (e.deltaY < 0) upward()
      else this.downward()
    }
    const touchStart = e => {
      const t = e.touches.length === 1 && e.touches[0]
      this.touch = t && {x: t.clientX, y: t.clientY}
    }
    const touchMove = e => {
      if (e.touches.length !== 1) { this.touch = null; return }
      const t = e.touches[0], from = this.touch
      if (!t || !from || this.aside(e.target)) return
      const dy = t.clientY - from.y
      if (Math.abs(dy) <= 4 || Math.abs(dy) <= Math.abs(t.clientX - from.x)) return
      this.touch = {x: t.clientX, y: t.clientY}
      this.swipedAt = Date.now()
      if (dy > 0) upward()
      else this.downward()
    }
    const press = e => {
      if (e.pointerType === "touch" || e.clientX < s.getBoundingClientRect().right - Math.max(16, s.offsetWidth - s.clientWidth)) return
      if (e.target.closest?.(WIDGET + ", " + FIELD) || this.aside(e.target)) return
      this.userScrolledUp = true
      this.release()
      this.dragging = true
    }
    const lift = () => { this.dragging = false }
    const key = e => {
      const el = e.target instanceof Element ? e.target : document.body
      if (e.defaultPrevented || el.closest(FIELD) || this.aside(el)) return
      if (e.key === " " && el.closest(WIDGET)) return
      if (UP.includes(e.key) || (e.key === " " && e.shiftKey)) upward()
      else if (DOWN.includes(e.key)) this.downward()
    }
    const select = () => {
      const sel = document.getSelection()
      if (sel && !sel.isCollapsed && this.el.contains(sel.anchorNode)) this.release()
    }
    const click = e => {
      const earlierBtn = e.target.closest("#show-earlier, #retry-earlier")
      if (earlierBtn) {
        this.readingEarlier = true
        this.readAhead = false
        this.userScrolledUp = true
        // A tap on it keeps the messages still. Jump to a turn can press it
        // from far above.
        this.earlierAnchor = earlierBtn.getBoundingClientRect().top < window.innerHeight
          ? this.entryAnchor(this.edge())
          : this.visibleAnchor()
        this.markEarlierBusy(earlierBtn)
      }
      const card = e.target.closest("[data-pill]"), pressed = card && e.target.closest(WIDGET)
      if (pressed) this.hold(pressed.matches("[aria-expanded]") || card.matches("[data-marker]") ? card : this.cardAfter(card))
      if (e.target.closest("summary, [data-show-all], #show-earlier, #retry-earlier, [phx-click=part_view], .o-council-row")) this.release()
    }
    const reveal = () => { this.payShift(); this.card = null; this.release(); this.held = Date.now() + 1500 }
    // Collapse on a long code block set the place itself, so changed() takes nothing back.
    const moved = () => { this.last = s.scrollTop }
    // What changes the width of the thread says so before and after, with its reason. A reason
    // that is never taken back keeps following off until they open another thread.
    const interaction = ({detail: {reason, on}}) => {
      if (!on) return this.locks.delete(reason)
      this.locks.add(reason)
      this.release()
    }
    // Home resets its waiting stream on every refresh, so by
    // beforeUpdate the list is empty and the page measures short.
    const patch = e => {
      if (!e.detail?.contains(this.el)) return
      this.claimRows()
      this.takeBack()
      this.holdAbove()
      this.preUpdate = this.measure()
    }
    const touched = () => { this.placed = false; this.stopHunt(); if (this.seeking) this.stopSeek() }
    // Enter in the palette starts the jump to their last message, and comes here after that.
    const typed = e => { if (!this.hunt || e.timeStamp > this.hunt.at) touched() }
    const halt = () => { if (this.owed) this.awaitStand(HALT_MS) }
    const drag = () => { this.finger = Date.now() + DRAG_MS }
    const drop = () => { this.finger = 0 }
    const toggleDiff = () => pushAside("toggle_diff", {})
    const toggleInspector = () => pushAside("toggle_inspector", {})
    const openImportCli = e => {
      e.preventDefault()
      pushAside("open_import_cli", {})
    }
    this.listeners = [
      [s, "thread:send", e => {
        this.sends.add(e.detail?.message_id)
        this.onSend()
      }, true],
      [s, "scroll", scroll, true], [s, "scrollend", () => this.settle(), true], [s, "wheel", wheel, true],
      // What they write on a card stays in sight while messages arrive below it.
      [this.el, "focusin", e => {
        if (!e.target.closest(".o-own-words")) return
        const card = e.target.closest("[data-pill]")
        card ? this.hold(card) : this.release()
      }, true],
      [window, "ontic:interaction", interaction, true],
      [s, "touchstart", touchStart, true], [s, "touchmove", touchMove, true], [s, "pointerdown", press, true],
      [window, "pointerup", lift, true], [window, "pointercancel", lift, true], [window, "keydown", key, true],
      [window, "ontic:reveal", reveal, true], [window, "ontic:moved", moved, true], [window, "ontic:last-sent", () => this.jumpSent(), true], [document, "selectionchange", select, true], [this.el, "click", click, true],
      [window, "ontic:patch", patch, true],
      [s, "wheel", touched, true], [s, "touchstart", touched, true], [s, "pointerdown", touched, true], [window, "keydown", typed, true],
      [s, "touchstart", halt, true], [s, "pointerdown", halt, true], [window, "keydown", halt, true],
      // A place set under a finger that drags would tear the page from it.
      [s, "touchmove", drag, true], [window, "touchend", drop, true], [window, "touchcancel", drop, true],
      [window, "ontic:toggle-diff", toggleDiff, true],
      [window, "ontic:toggle-inspector", toggleInspector, true],
      [window, "ontic:open-import-cli", openImportCli, false],
      [window, "pagehide", () => this.flushScroll(), true],
      [document, "visibilitychange", () => {
        if (document.hidden) this.flushScroll()
        else this.saveScroll()
      }, true],
    ]
    for (const [target, type, fun, passive] of this.listeners) {
      target.addEventListener(type, fun, passive ? {passive: true} : false)
    }
    this.handleEvent("composer:sent", ({message_id} = {}) => {
      if (!this.sends.delete(message_id)) this.onSend()
      else if (this.mode === "end") this.toEnd(false)
    })
    this.handleEvent("thread:follow", () => this.queueFollow())
    if (this.el.dataset.loading === "true") {
      if (this.top) {
        this.mode = "free"
        this.landTop()
      }
      this.setReady(false)
      this.watch()
      this.watchEarlier()
    } else {
      this.open()
    }
    this.watchRows()
    this.noteRows()
  },
  setReady(ready) {
    const entries = this.el.querySelector("#entries")
    if (entries) entries.dataset.threadReady = ready ? "true" : "false"
  },
  placeKey() {
    return this.el.querySelector("#home") ? "/" : this.el.dataset.thread
  },
  // Rows that leave at the top pull the end up. The page can be as tall as before again
  // once the browser tells of it, and that is no scroll of the reader's.
  pulledIn() {
    const from = this.preUpdate?.at
    if (this.follows() && from === this.last && this.scroller.scrollTop < from) this.last = this.scroller.scrollTop
  },
  // At the end of a thread a patch keeps the end in view. On Home
  // nothing follows, so its end is a place to hold.
  follows() {
    return this.mode === "end" && this.el.dataset.top !== "true" && this.locks.size === 0
  },
  // A press on a card that waits for them stops following until they go to the end
  // themselves. With no card to hold, the row they read first stays.
  hold(card) {
    if (this.place === "/") return
    if (this.follows()) this.paused = this.dock?.offsetHeight || 0
    this.card = card && {id: card.id, seen: false}
    this.release()
  },
  // The next card that waits. The one they answer gets lower or goes, and this one must not
  // move.
  cardAfter(card) {
    const cards = [...this.el.querySelectorAll("[data-pill]")]
    return cards.slice(cards.indexOf(card) + 1).find(({dataset}) => (dataset.status || "pending") === "pending")
  },
  // The card that stays, from when it comes in view until it leaves it.
  heldCard() {
    const card = this.card && document.getElementById(this.card.id), box = card?.getBoundingClientRect()
    const line = this.scroller.getBoundingClientRect().bottom - (this.dock?.offsetHeight || 0)
    const seen = !!box && box.bottom > this.edge() && box.top < line
    if (this.card?.seen && !seen) this.card = null
    else if (seen) this.card.seen = true
    return seen ? card : null
  },
  measure() {
    return {
      place: this.place,
      colWidth: this.col?.offsetWidth || 0,
      anchor: this.follows() && this.place !== "/" ? null : this.visibleAnchor(),
      edge: this.edge(),
      at: this.scroller.scrollTop,
      scrollTop: Math.max(0, this.scroller.scrollTop + this.owed - this.blank(this.lead)),
      centered: this.el.dataset.centered === "true"
    }
  },
  // A place in a window around an older turn says nothing about the newest page,
  // which is what the thread opens with, so the place from before it stays. So it
  // does where a link landed on a card, until they come to the thread's end.
  saveScroll({anchor, edge, scrollTop, centered} = this.measure()) {
    if (centered && (this.mode !== "end" || this.older())) return
    if (!this.place || this.seeking || this.el.dataset.loading === "true") return
    if (this.gapped && this.placed) return
    anchor = anchor?.under || anchor
    const state = this.mode === "end"
      ? {mode: "end", anchorId: null, offsetTop: 0, scrollTop: 0, seen: this.tail}
      : {mode: "free", anchorId: anchor?.id || null, offsetTop: anchor ? anchor.top - edge : 0, scrollTop, pages: this.pages, seen: this.tail}
    const key = this.place
    this.scrollMemory.set(key, state)
    if (this.scrollMemory.size > 50) {
      const oldest = this.scrollMemory.keys().next().value
      this.scrollMemory.delete(oldest)
    }
    // The store's writes block the page and go to disk, so a scroll keeps the place in
    // memory and the store gets it once they pause.
    const text = JSON.stringify(state)
    if (this.unsaved?.key === key && this.unsaved.text === text) return
    if (this.unsaved?.key !== key) this.flushScroll()
    // In a tab nobody looks at only the page moves, so the place of another tab stays.
    if (document.hidden && !this.unsaved) return
    this.unsaved = {key, text}
    clearTimeout(this.saveTimer)
    // While they follow the end only the rows they have seen change. The store gets
    // those when they leave.
    if (state.mode === "end" && this.endStored === key) return
    this.saveTimer = setTimeout(() => this.flushScroll(), SAVE_DELAY_MS)
  },
  flushScroll() {
    clearTimeout(this.saveTimer)
    if (!this.unsaved) return
    const {key, text} = this.unsaved
    this.unsaved = null
    this.endStored = this.scrollMemory.get(key)?.mode === "end" ? key : null
    try {
      const store = this.store(key)
      if (store.getItem(SCROLL_KEY + key) !== text) store.setItem(SCROLL_KEY + key, text)
    } catch {}
  },
  // This machine keeps no visits to a linked thread, so its place outlives the tab.
  store(key) { return key.startsWith("peer:") ? localStorage : sessionStorage },
  loadScroll() {
    const key = this.place
    if (!key) return null
    if (this.scrollMemory.has(key)) return this.scrollMemory.get(key)
    try {
      const raw = this.store(key).getItem(SCROLL_KEY + key)
      if (!raw) return null
      const parsed = JSON.parse(raw)
      if (parsed && (parsed.mode === "end" || parsed.mode === "free")) {
        this.scrollMemory.set(key, parsed)
        return parsed
      }
    } catch {}
    return null
  },
  edge() {
    return document.getElementById("thread-top")?.getBoundingClientRect().bottom || 0
  },
  // The row they read first under the header, which a patch leaves in place.
  visibleAnchor() {
    const edge = this.edge()
    const home = document.getElementById("home")
    if (home) return this.homeAnchor(home, edge)
    const under = this.entryAnchor(edge), row = this.heldCard()
    if (!row) return under
    // A linked thread drops the line of what is answered. The next line then stays instead.
    const after = row.matches("[data-marker]") && row.nextElementSibling
    const line = this.scroller.getBoundingClientRect().bottom - (this.dock?.offsetHeight || 0)
    const top = after && after.getBoundingClientRect().top
    return {
      row, id: row.id, top: row.getBoundingClientRect().top, under,
      after: after && top < line ? {row: after, id: after.id, top, under} : null
    }
  },
  // At the top this is #home itself, so nothing inside it moves the page.
  homeAnchor(home, edge) {
    let row = home
    // A display: contents wrapper has no box, so its children stand in for it.
    const boxes = el => Array.from(el.children).flatMap(child => child.getClientRects().length ? child : boxes(child))
    while (!row.matches("li") && row.getBoundingClientRect().top < edge) {
      const next = boxes(row).find(el => el.getBoundingClientRect().bottom > edge)
      if (!next) break
      row = next
    }
    const list = row.parentElement
    return {
      row, id: row.id, top: row.getBoundingClientRect().top,
      next: row.nextElementSibling?.id, list: list.id, index: Array.from(list.children).indexOf(row)
    }
  },
  entryAnchor(edge) {
    const entries = this.el.querySelector("#entries")
    if (!entries || entries.children.length === 0) return null
    let row = this.rowUnder(entries, edge) || entries.firstElementChild
    if (row?.id.startsWith("entry-day-") && row.nextElementSibling) row = row.nextElementSibling
    if (!row) return null
    const box = row.getBoundingClientRect()
    // A long message can wrap anew above the paragraph they read, so that one stays.
    const part = box.top < edge ? this.partUnder(row, box, edge) : null
    return {
      row, id: row.id, top: box.top, part, partTop: part?.getBoundingClientRect().top,
      whole: box.top < edge ? this.wholeUnder(part || row, row, edge) : null
    }
  },
  // The first row that ends under `line`.
  rowUnder(entries, line) {
    const rows = entries.children
    let low = 0, high = rows.length
    while (low < high) {
      const mid = (low + high) >> 1
      if (rows[mid].getBoundingClientRect().bottom <= line) low = mid + 1
      else high = mid
    }
    return rows[low]
  },
  // The paragraph right under the header, which can also end between two of them. Where each
  // one stands in its row is read once, and again when the row gets another size.
  partUnder(row, {top, width, height}, edge) {
    const cut = this.cut
    if (cut?.row !== row || cut.width !== width || cut.height !== height || !cut.parts.every(({el}) => el.isConnected)) {
      const parts = [...row.querySelectorAll(BLOCK)].map(el => {
        const box = el.getBoundingClientRect()
        return {el, from: box.top - top, to: box.bottom - top}
      })
      this.cut = {row, width, height, parts}
    }
    for (const px of [8, 24, 40]) {
      const at = edge + px - top
      const part = this.cut.parts.findLast(({from, to}) => from <= at && at < to)
      if (part) return part.el
    }
    return null
  },
  // What begins first under the one the header cuts, in the upper half of the view.
  wholeUnder(cut, row, edge) {
    let el = cut
    for (let n = 0; n < 8 && el; n++) {
      while (el !== row && !el.nextElementSibling) el = el.parentElement
      el = el.nextElementSibling
      if (!el || !el.getClientRects().length) continue
      const {top} = el.getBoundingClientRect()
      if (top > edge + this.readingHeight() / 2) return null
      if (top >= edge) return {el, top}
    }
    return null
  },
  // Puts an anchor's row back where it was and returns what it held. A
  // Home row they settled is gone, so the next one takes its place, under
  // the header when the settled row began above it. After the page's
  // last row that is the one pulled in from beyond it, or the last left.
  // In a column of another width what the header cuts has other lines, so `wrapped` keeps
  // what begins under it. All they read from there on then stays.
  restore(anchor, wrapped = false) {
    if (!anchor) return null
    const whole = wrapped && anchor.whole?.el.isConnected && anchor.whole
    let row = anchor.row.isConnected ? anchor.row : document.getElementById(anchor.id)
    let top = anchor.top
    if (!row && anchor.index >= 0) {
      const rows = document.getElementById(anchor.list)?.children || []
      row = document.getElementById(anchor.next) || rows[anchor.index] || rows[rows.length - 1]
      top = Math.max(top, this.edge())
    }
    if (!row && anchor.after) this.card = {id: anchor.after.id, seen: false}
    if (!row) return this.restore(anchor.after || anchor.under)
    const delta = whole
      ? whole.el.getBoundingClientRect().top - whole.top
      : anchor.part?.isConnected
      ? anchor.part.getBoundingClientRect().top - anchor.partTop
      : row.getBoundingClientRect().top - top
    // The browser can have pulled the page to this very place. Then that is no pull to take back.
    if (Math.abs(delta) > 0.5) this.shift(delta)
    else this.last = this.scroller.scrollTop
    return {...anchor, row, id: row.id, top}
  },
  blank(space = this.spacer) { return parseFloat(space?.style.height) || 0 },
  // Moves the page so that what they read stays, also where the thread is too short for it:
  // then blank space over the first row or under the last one makes up the rest.
  move(delta) {
    const s = this.scroller, blank = this.blank(this.lead)
    const to = s.scrollTop - blank + delta, lead = this.place === "/" ? 0 : Math.max(this.above(), -to)
    if (this.lead && lead !== blank) this.lead.style.height = lead + "px"
    this.room(to + lead)
    if (Math.abs(to + lead - s.scrollTop) > 0.5) s.scrollTop = to + lead
    this.last = s.scrollTop
  },
  // Their own way to the end needs no blank space but the room for older messages.
  close() {
    if (this.spacer) this.spacer.style.height = "0px"
    this.makeRoom()
  },
  // The room over the first row: none at the start of the thread, where nothing scrolls, or
  // in a picture of the whole page (assets/js/page_snap.js).
  above() {
    const s = this.scroller
    return this.place !== "/" && document.documentElement.dataset.snapping !== "full" && this.el.querySelector("#show-earlier, #retry-earlier") &&
      s.scrollHeight - this.blank(this.lead) > s.clientHeight ? ROOM_PX : 0
  },
  makeRoom() {
    const s = this.scroller, room = this.above(), more = room - this.blank(this.lead)
    if (!this.lead || !more) return
    const top = s.scrollTop
    this.lead.style.height = room + "px"
    s.scrollTop = top + more
    this.last = s.scrollTop
  },
  // Wheel or finger still move the page.
  swiping() {
    return this.finger > Date.now() || Date.now() - this.swipedAt < MOVING_MS
  },
  // They can get ahead of the messages that load, into the room. A swipe runs on there and
  // once it stands the first row comes to them. Any other way there ends at that row, and so
  // does a swipe at the start of the thread.
  bounds(stands = false) {
    const blank = this.blank(this.lead), over = blank - this.scroller.scrollTop - this.owed
    if (blank < ROOM_PX || over <= 0) return
    if (this.above() && over < this.readingHeight()) return
    if (this.above() && !stands && this.swiping()) return this.awaitStand()
    this.payShift(over)
  },
  // A page that got shorter keeps blank space under its last row, so the browser does not
  // pull the text down. What comes in uses it up.
  room(top = this.scroller.scrollTop) {
    if (!this.spacer || this.place === "/") return
    const s = this.scroller, blank = this.blank()
    let rows = s.scrollHeight - blank, high = blank
    // A thread that ends above the bottom of the page is measured as tall as the page. A
    // full page of blank space shows how tall its rows are.
    if (top > 0 && s.scrollHeight <= s.clientHeight) {
      high = blank + s.clientHeight
      this.spacer.style.height = high + "px"
      rows = s.scrollHeight - high
    }
    const need = Math.max(0, Math.ceil(top + s.clientHeight - rows))
    if (need !== high) this.spacer.style.height = need + "px"
  },
  // Moves the page by what came or went above. A position set in a running scroll takes back
  // the way the browser went meanwhile, and in WebKit it ends a wheel scroll. So the column's
  // margin takes it, until the page stands.
  shift(px) {
    const s = this.scroller
    if (this.owed || (s.scrollTop > 0 && this.moving())) {
      this.owed += px
      this.js().setAttribute(this.col, "style", "margin-top: " + -this.owed + "px")
      this.awaitStand()
      this.last = s.scrollTop
    } else this.move(px)
  },
  awaitStand(ms = STAND_MS) {
    const s = this.scroller, top = s.scrollTop
    clearTimeout(this.standTimer)
    // The frame after the timer has the newest place, also when the browser was busy.
    this.standTimer = setTimeout(() => requestAnimationFrame(() => {
      if (this.gone) return
      if (s.scrollTop !== top || this.finger > Date.now()) return this.awaitStand()
      this.payShift()
      if (this.blank(this.lead) !== this.above()) this.move(0)
      this.bounds(true)
    }), ms)
  },
  // `over` is how far into the room they are when the first row comes to them.
  payShift(over = 0) {
    clearTimeout(this.standTimer)
    if (!this.owed && !over) return
    const px = this.owed + over
    if (this.owed) this.js().removeAttribute(this.col, "style")
    this.owed = 0
    this.move(px)
  },
  markEarlierBusy(btn) {
    if (!btn || btn.dataset.optimisticBusy === "true") return
    btn.dataset.optimisticBusy = "true"
    this.pages++
    btn.setAttribute("aria-busy", "true")
  },
  onEarlierIntersect(entries) {
    if (entries.some(entry => entry.isIntersecting)) this.readEarlier()
  },
  // Loads the page before once they go up and its button is near. The observer speaks only
  // when the button comes near, so each move up asks too, also where nothing can scroll.
  readEarlier() {
    const btn = this.observedEarlier
    if (
      !btn?.isConnected ||
      this.mode !== "free" ||
      !this.userScrolledUp ||
      this.readingEarlier ||
      this.restoring ||
      this.el.dataset.loading === "true" ||
      btn.disabled ||
      btn.getAttribute("aria-busy") === "true" ||
      btn.getBoundingClientRect().bottom < this.scroller.getBoundingClientRect().top - EARLIER_PX
    ) return
    this.readingEarlier = this.readAhead = true
    this.earlierAnchor = this.visibleAnchor()
    this.markEarlierBusy(btn)
    pushAside("show_earlier", {})
  },
  watchEarlier() {
    if (!this.earlierIO) return
    const btn = this.el.querySelector("#show-earlier")
    if (btn === this.observedEarlier) return
    if (this.observedEarlier) {
      this.earlierIO.unobserve(this.observedEarlier)
      this.observedEarlier = null
    }
    if (btn) {
      this.observedEarlier = btn
      this.earlierIO.observe(btn)
    }
  },
  // LiveView empties the list by the mark of its rows, and puts a new row above the first one
  // without a mark. So a row that lost it, or has the one of an older build, would outlive its
  // thread under the messages of the next. Each has the right one before a patch.
  claimRows() {
    const entries = this.el.querySelector("#entries"), ref = entries?.dataset.stream
    if (!ref) return
    for (const row of entries.querySelectorAll(`:scope > :not([data-phx-stream="${ref}"])`)) row.setAttribute("data-phx-stream", ref)
  },
  disconnected() {
    if (this.rejoining) return
    const entries = this.el.querySelector("#entries")
    if (entries && entries.children.length > 0) {
      entries.setAttribute("phx-update", "ignore")
      this.rejoining = entries
    }
    this.rejoinAnchor = this.visibleAnchor()
    // The reconnect opens Home again. That is no visit, so they stay at the
    // card they read.
    this.returning = this.place === "/" && this.scroller.scrollTop > 1
  },
  reconnected() {
    this.resumeStream()
    this.watch()
    this.watchEarlier()
    if (this.el.dataset.rejoining !== "true" && this.mode === "end") {
      this.close()
      this.toEnd(false)
    }
  },
  beforeUpdate() {
    this.resumeStream()
    if (this.preUpdate) this.saveScroll(this.preUpdate)
  },
  resumeStream() {
    const entries = this.rejoining || this.el.querySelector("#entries")
    if (entries && entries.getAttribute("phx-update") !== "stream") {
      entries.setAttribute("phx-update", "stream")
    }
    this.rejoining = null
  },
  updated() {
    // First, since what follows measures, and would style the rows with old marks.
    this.markRows()
    this.redrawn()
    this.noteRows()
  },
  redrawn() {
    this.resumeStream()
    this.pulledIn()
    this.col = document.getElementById("thread-col")
    this.watchEarlier()
    if (this.hunt) this.later(() => this.hunting())
    const older = this.older()
    if (this.wasOlder && !older) this.passed()
    this.wasOlder = older
    const nowRejoining = this.el.dataset.rejoining === "true"
    const finishedRejoin = this.wasRejoining && !nowRejoining
    // No drop comes before this one, so where they read is kept here.
    if (this.el.dataset.readsAgain === "true") this.rejoinAnchor ||= this.visibleAnchor()
    this.wasRejoining = nowRejoining
    // A lost connection is no visit: who followed the end goes on following it.
    const stay = (nowRejoining || finishedRejoin) && this.follows()
    if (!nowRejoining && (this.rejoinAnchor || finishedRejoin)) {
      this.watch()
      this.close()
      if (this.follows() || (!this.restore(this.rejoinAnchor) && finishedRejoin)) {
        this.toEnd(false)
      }
      this.rejoinAnchor = null
    }
    const nextThread = this.el.dataset.thread
    const nextPlace = this.placeKey()
    const nextTop = this.el.dataset.top === "true"
    const nextSeq = this.el.dataset.historySeq
    const nextLoading = this.el.dataset.loading === "true"
    const revision = this.el.dataset.earlier
    const enteredTop = nextTop && !this.top
    this.top = nextTop
    if (nextThread !== this.thread || nextPlace !== this.place) {
      this.flushScroll()
      this.payShift()
      this.earlier = revision
      this.historySeq = nextSeq
      this.thread = nextThread
      this.place = nextPlace
      this.pages = 0
      this.returning = false
      this.again = null
      this.newest = this.marked = null
      this.tail = []
      this.locks.clear()
      this.stopHunt()
      this.dropSeek()
      if (nextTop) {
        this.mode = "free"
        this.userScrolledUp = false
        this.stopGlide()
        cancelAnimationFrame(this.frame)
        this.frame = null
        this.landTop()
      }
      if (nextLoading) {
        this.setReady(false)
        this.watch()
        this.drawPill(true)
      } else {
        this.open()
      }
      return
    }
    // A followed ?item= lands a thread at its top.
    const landed = enteredTop
    if (landed) {
      this.mode = "free"
      this.userScrolledUp = false
      this.stopGlide()
      cancelAnimationFrame(this.frame)
      this.frame = null
      this.landTop()
    }
    if (nextSeq !== this.historySeq) {
      // A linked thread opens with the page kept here, then its machine's own comes. On a
      // first visit nothing in that one is new to them: both are the same visit.
      const same = this.unvisited && this.historySeq === "1" && this.follows()
      this.historySeq = nextSeq
      this.earlier = revision
      // The same page of the same thread is read anew, such as when an answer wakes its
      // session. That is no visit, so what they read stays where it stood before the first
      // patch of it. A window around an older turn is another page.
      // The gap a linked thread waits in until its machine answers is no such place.
      if (this.waits && this.placed) this.unmark()
      else if (!this.preUpdate?.centered) this.again ||= this.preUpdate?.anchor
      if (!nextLoading) {
        this.open(stay || same)
      } else {
        this.setReady(false)
      }
      return
    }
    if (this.seeking) {
      this.earlier = revision
      this.seek()
      return
    }
    if (revision !== this.earlier) {
      this.readingEarlier = false
      // Two pages can be on the way at once. The first one used the anchor up.
      // Read ahead, a page comes while they scroll. Then the row goes back to where it stood
      // right before, since the last scroll event is older than the scroll itself.
      const now = this.readAhead && this.preUpdate?.anchor
      this.readAhead = false
      this.restore(now || this.earlierAnchor || this.preUpdate?.anchor)
      this.bounds()
      this.earlierAnchor = null
      this.earlier = revision
      this.drawPill()
      if (Date.now() - (this.upwardAt || 0) < UPWARD_MS) this.later(() => this.readEarlier())
      return
    }
    this.earlier = revision
    const prev = this.preUpdate
    this.preUpdate = null
    // The first patch of a new read already moves the lines, and what is there still shows.
    if (nextLoading && prev && prev.place === this.place && !prev.centered && !this.follows()) {
      this.again ||= prev.anchor
      this.restore(this.again)
    }
    if (!nextLoading && prev && prev.place === this.place) {
      const curWidth = this.col?.offsetWidth || 0
      const widthChanged = curWidth !== prev.colWidth
      if (widthChanged) {
        this.colWidth = curWidth
        this.colGuardUntil = Date.now() + COL_GUARD_MS
      }
      if (this.follows()) {
        if (widthChanged) this.toEnd(false)
        // A reply that grew glides, as it does for the observer.
        else if (this.gap() > 1) this.queueFollow()
      } else if (!landed) {
        const held = this.restore(prev.anchor)
        if (held && widthChanged) this.colAnchor = held
      }
    }
    if (!nextLoading) this.setReady(true)
  },
  destroyed() {
    this.gone = true
    this.saveScroll()
    this.flushScroll()
    this.dropSeek()
    cancelAnimationFrame(this.frame)
    clearTimeout(this.pillShowTimer)
    this.stopGlide()
    this.stopHunt()
    if (this.pill) this.pill.onpointerdown = this.pill.onclick = null
    this.ro.disconnect()
    this.rowSizes.disconnect()
    clearTimeout(this.standTimer)
    this.mo.disconnect()
    this.marks.disconnect()
    this.earlierIO?.disconnect()
    for (const [target, type, fun] of this.listeners) target.removeEventListener(type, fun)
  },
  // What app.css reads of #entries: the kind of its last row, and which row holds the
  // newest reply, whose Copy reply always shows.
  markRows() {
    const rows = this.el.querySelector("#entries")
    if (!rows) return
    const last = rows.lastElementChild?.dataset.row
    if (rows.dataset.lastRow !== last) {
      if (last) rows.dataset.lastRow = last
      else delete rows.dataset.lastRow
    }
    let reply = rows.lastElementChild
    while (reply && !("copyRow" in reply.dataset)) reply = reply.previousElementSibling
    if (this.reply !== reply) this.reply?.removeAttribute("data-newest-copy")
    this.reply = reply
    if (reply && !("newestCopy" in reply.dataset)) reply.dataset.newestCopy = ""
  },
  open(stay = false) {
    const back = this.returning ? this.preUpdate?.anchor || this.rejoinAnchor : this.again
    this.again = null
    cancelAnimationFrame(this.frame)
    clearTimeout(this.pillShowTimer)
    this.pillShowTimer = null
    this.frame = null
    this.held = 0
    this.down = 0
    this.card = this.paused = null
    this.readingEarlier = false
    this.earlierAnchor = null
    this.rejoinAnchor = null
    this.userScrolledUp = false
    this.stopGlide()
    this.jump = false
    this.close()
    this.sends.clear()
    this.sent = undefined
    this.watch()
    this.watchEarlier()
    this.colWidth = this.col?.offsetWidth || 0
    this.height = this.readingHeight()
    this.dropSeek()
    if (this.el.dataset.rejoining !== "true") this.returning = false
    this.unvisited = !this.loadScroll()
    this.restoreOrLand(back, stay)
    this.setReady(!this.seeking)
    const mode = this.mode
    const top = this.el.dataset.top === "true"
    this.later(() => {
      if (this.mode === mode && this.el.dataset.loading !== "true") {
        if (mode === "end") this.landEnd()
        else if (top && !back) this.landTop()
      }
    })
  },
  restoreOrLand(back = null, stay = false) {
    this.restoring = true
    this.placed = this.gapped = this.waits = false
    this.wasOlder = this.older()
    const s = this.scroller
    const top = this.el.dataset.top === "true"
    const centered = this.el.dataset.centered === "true"
    const saved = !top && !centered ? this.loadScroll() : null
    if (top) {
      this.mode = "free"
      if (!this.restore(back)) this.landTop()
    } else if (centered) {
      this.mode = "free"
      this.last = s.scrollTop
      if (!this.firstNew(this.loadScroll())) this.see(this.el.querySelector("#entries")?.lastElementChild || null)
    } else if (back && this.restore(back)) {
      this.mode = "free"
      this.restoreGuardUntil = Date.now() + 120
      this.placed = true
      // The card they answered goes on being what stays.
      if (back.under) this.card = {id: back.id, seen: false}
      this.colAnchor = this.visibleAnchor()
    } else if (!stay && this.lost(saved)) {
      this.mode = "free"
      this.restoreGuardUntil = Date.now() + 120
      this.placed = true
      // A linked machine that has not answered yet sends no older page.
      if (document.getElementById("show-earlier").disabled) {
        this.waits = true
        this.landGap(saved)
      } else {
        const seeking = this.seeking = {...saved, pages: Math.max(saved.pages || 0, SEEK_PAGES)}
        this.seekTimer = setTimeout(() => this.stopSeek(), SEEK_MS)
        this.later(() => { if (this.seeking === seeking) this.seek() })
      }
    } else {
      this.resume(saved, stay)
    }
    this.restoring = false
    this.drawPill(true)
  },
  resume(saved, stay = false) {
    if (saved?.mode === "free") {
      this.mode = "free"
      this.markNew(this.firstNew(saved))
      this.restoreGuardUntil = Date.now() + 120
      this.placed = true
      this.land(saved)
      return
    }
    const first = stay ? null : this.firstNew(saved)
    this.mode = "end"
    this.landEnd()
    if (first && first.getBoundingClientRect().top < this.edge()) this.landNew(this.markNew(first))
  },
  // A page opens with fewer turns than it had once a visit is stamped, and a linked one
  // with its newest 50 rows. The row to come back to can be older than those.
  lost(saved) {
    if (!saved || !document.getElementById("show-earlier")) return false
    if (saved.mode === "free") return !!saved.anchorId && !this.savedRow(saved)
    return !!saved.seen?.length && !this.el.dataset.lastVisit && !document.getElementById("entry-new") &&
      !saved.seen.some(id => document.getElementById(id))
  },
  // It is further up than the pages loaded for it, so every message here is new.
  landGap(saved) {
    const first = this.el.querySelector("#entries").firstElementChild
    this.gapped = true
    this.newest = null
    this.tail = saved.seen || []
    if (first) this.landNew(this.markNew(first))
  },
  // The server knows of newer messages than the page holds. Show newer leaves when a
  // page fails, so no button says it.
  older() { return this.el.dataset.hasNewer === "true" },
  // They came to the end of the thread from an older part of it: what filled the page
  // on the way is history, but for what stands under the server's marker.
  passed() {
    const marker = document.getElementById("entry-new")
    this.see(marker ? marker.previousElementSibling : this.el.querySelector("#entries")?.lastElementChild || null)
  },
  // The first row they have not seen, null when no message is new. This browser knows
  // the row they saw last. The server's New since marker, or a last visit with no
  // marker after it, knows of their other devices. The later of the two counts, but a
  // place they scrolled up to is this browser's own.
  firstNew(saved) {
    const rows = this.el.querySelector("#entries")
    if (!rows?.lastElementChild) return null
    const within = id => { const row = document.getElementById(id); return row?.parentElement === rows ? row : null }
    const marker = within("entry-new")
    const mine = (saved?.seen || []).map(within).find(Boolean) || null
    const theirs = marker ? marker.previousElementSibling : this.el.dataset.lastVisit ? rows.lastElementChild : null
    const later = mine && theirs && mine.compareDocumentPosition(theirs) & Node.DOCUMENT_POSITION_FOLLOWING
    const seen = mine && (saved.mode === "free" || !later) ? mine : theirs
    this.see(seen)
    const first = seen ? seen.nextElementSibling : marker
    return this.messagesFrom(first) > 0 ? first : null
  },
  messagesFrom(row) {
    let count = 0
    for (; row; row = row.nextElementSibling) if (row.querySelector(MESSAGE)) count++
    return count
  },
  // The divider over the first new row: the server's marker where the page has one.
  markNew(first) {
    if (!first) return null
    const drawn = this.marked && document.getElementById(this.marked)
    if (drawn) return drawn
    const marker = document.getElementById("entry-new")
    if (!marker) this.js().setAttribute(first, "data-new", "true")
    this.marked = (marker || first).id
    return first
  },
  // Once they are back at the end the divider goes, out of their sight.
  dropMark() {
    const row = document.getElementById(this.marked)
    if (row && row.getBoundingClientRect().bottom >= this.edge()) return
    this.unmark()
  },
  unmark() {
    const row = document.getElementById(this.marked)
    if (row?.id === "entry-new") this.js().setAttribute(row, "hidden", "")
    else if (row) this.js().removeAttribute(row, "data-new")
    this.marked = null
  },
  // What they saw last stays above the first new row. Rows get their real height as
  // they come near, so the next frame sets the place right.
  landNew(first) {
    const place = {anchorId: first.id, offsetTop: Math.round(this.readingHeight() * 0.3)}
    this.mode = "free"
    this.restoreGuardUntil = Date.now() + 120
    this.placed = true
    this.land(place)
    this.later(() => { if (this.placed && this.mode === "free") this.land(place) })
  },
  savedRow({anchorId}) {
    const row = anchorId && document.getElementById(anchorId)
    return row && this.el.contains(row) ? row : null
  },
  land(saved) {
    this.payShift()
    const s = this.scroller, row = this.savedRow(saved)
    if (row) s.scrollTop += (row.getBoundingClientRect().top - this.edge()) - (saved.offsetTop || 0)
    else s.scrollTop = Math.min((saved.scrollTop || 0) + this.blank(this.lead), Math.max(0, s.scrollHeight - s.clientHeight))
    this.last = s.scrollTop
    this.colAnchor = this.visibleAnchor()
  },
  // A thread opens with its newest page. A place above it takes as many older pages as
  // they had loaded, or SEEK_PAGES, with the messages hidden until then.
  seek() {
    const btn = document.getElementById("show-earlier")
    const rows = this.el.querySelector("#entries").children
    const from = rows[0]?.id + rows[1]?.id
    this.setReady(false)
    if (btn && (btn.disabled || from === this.seekFrom)) return
    if (!btn || !this.lost(this.seeking) || this.pages >= this.seeking.pages) return this.stopSeek()
    this.seekFrom = from
    this.markEarlierBusy(btn)
    pushAside("show_earlier", {})
  },
  stopSeek() {
    const saved = this.seeking
    this.dropSeek()
    this.restoring = true
    if (this.lost(saved)) this.landGap(saved)
    else this.resume(saved)
    this.restoring = false
    this.setReady(true)
    this.drawPill(true)
  },
  dropSeek() {
    clearTimeout(this.seekTimer)
    this.seeking = this.seekFrom = null
  },
  landEnd() {
    this.payShift()
    const s = this.scroller
    s.scrollTop = this.end()
    this.last = s.scrollTop
    this.drawPill(true)
  },
  landTop() {
    this.payShift()
    this.makeRoom()
    const s = this.scroller
    s.scrollTop = this.last = this.blank(this.lead)
    this.drawPill(true)
  },
  later(fun) {
    const place = this.place
    requestAnimationFrame(() => { if (!this.gone && this.place === place) fun() })
  },
  watch() {
    const dock = this.dock = document.getElementById("composer-dock")
    const worker = document.getElementById("thread-worker")
    // Its line can go as the ask pill's comes, and the dock is then as tall as before.
    const pill = document.getElementById("thread-return")
    const col = this.col = document.getElementById("thread-col")
    const pinned = document.querySelectorAll("#pending-approvals, #pinned-item, [data-waiting-actions]")
    for (const el of [...this.el.children, this.scroller, col, dock, pill, worker, ...pinned]) {
      if (!el || el === this.spacer || el === this.lead || this.seen.has(el)) continue
      this.seen.add(el)
      this.ro.observe(el, {box: "border-box"})
    }
    for (const el of this.seen) if (!el.isConnected) { this.ro.unobserve(el); this.seen.delete(el) }
  },
  // Tells of each row that gets another height.
  watchRows() {
    const rows = new Set(this.el.querySelector("#entries")?.children)
    for (const row of rows) if (!this.sized.has(row)) this.rowSizes.observe(row)
    for (const row of this.sized) if (!rows.has(row)) this.rowSizes.unobserve(row)
    this.sized = rows
  },
  // Keeps how far below the first row the ones stand that must not move: the row under the
  // header, the one in the middle of the view and the one with the held card.
  noteRows() {
    const entries = this.el.querySelector("#entries")
    this.stood = null
    if (!entries?.firstElementChild) return
    const edge = this.edge(), card = this.heldCard()
    const stands = row => ({row, px: this.below(entries, row)})
    this.stood = {
      read: stands(this.rowUnder(entries, edge)),
      middle: stands(this.rowUnder(entries, edge + this.readingHeight() / 2)),
      card: card && {id: card.id, ...stands(this.rowOf(entries, card))}
    }
  },
  // The row that holds `card`, else the first one after it.
  rowOf(entries, card) {
    return card.closest("#entries > *") || [...entries.children].find(row =>
      row.compareDocumentPosition(card) & Node.DOCUMENT_POSITION_PRECEDING)
  },
  // With no row it is the end of the last one.
  below(entries, row) {
    const {top, bottom} = entries.getBoundingClientRect()
    return (row ? row.getBoundingClientRect().top : bottom) - top
  },
  // A widget or a picture above the reader that gets another height moves the page by as
  // much, so what they read stays. On their way up they come from below, so all from the
  // middle of the view down stays. A page that comes in has its own way (restore).
  holdAbove() {
    const entries = this.el.querySelector("#entries"), stood = this.stood
    if (entries && stood) {
      const up = Date.now() - (this.upwardAt || 0) < UPWARD_MS
      const card = this.heldCard()
      const {row, px} = card && stood.card?.id === card.id ? stood.card : up ? stood.middle : stood.read
      const moved = !row || row.isConnected ? this.below(entries, row) - px : 0
      if (Math.abs(moved) >= 0.5 && this.mode === "free" && !this.restoring && !this.seeking) this.shift(moved)
    }
    this.noteRows()
  },
  // An older page can land after the push and before the first scroll event.
  moving() {
    return this.finger > Date.now() || Date.now() - Math.max(this.scrolledAt || 0, this.pushedAt || 0) < MOVING_MS
  },
  movingDown() {
    return this.moving() && this.down > Date.now()
  },
  readingHeight() {
    return this.scroller.clientHeight - (this.dock?.offsetHeight || 0)
  },
  changed(entries) {
    if (this.scroller.scrollHeight + " " + this.scroller.clientHeight !== this.size) this.resized = true
    const nextWidth = this.col?.offsetWidth || 0
    const widthChanged = nextWidth > 0 && this.colWidth > 0 && nextWidth !== this.colWidth
    if (widthChanged) {
      this.colWidth = nextWidth
      this.colGuardUntil = Date.now() + COL_GUARD_MS
    } else if (nextWidth > 0) {
      this.colWidth = nextWidth
    }
    const guardingCol = widthChanged || Date.now() < this.colGuardUntil
    const height = this.readingHeight()
    const lost = this.height - height
    this.height = height
    if (guardingCol) {
      if (this.follows()) {
        this.toEnd(false)
      } else if (this.held <= Date.now()) {
        this.restore(this.colAnchor, true)
      }
      this.noteRows()
      this.drawPill()
      return
    }
    if (this.mode === "end") {
      if (this.el.dataset.top !== "true") {
        // The column grows with every reply, so only its width (above) is a layout change.
        const outside = entries.some(e => e.target !== this.col && !this.el.contains(e.target))
        this.queueFollow(lost !== 0 || outside)
      }
    } else this.takeBack()
    if (this.blank()) this.later(() => this.room())
    this.drawPill()
  },
  // The dock lies over the thread, so a taller one moves no text. At the end the browser
  // pulls the page down as the dock gets lower, and that is taken back. A patch can come
  // before the observer has seen the lower dock, and must not take the pulled place for theirs.
  takeBack() {
    if (this.mode === "end" || this.last - this.scroller.scrollTop <= 0.5 || this.gap() >= 1 || this.movingDown()) return
    // On their way up through the blank space the end comes with them. That is no pull.
    if (Date.now() - (this.upwardAt || 0) < UPWARD_MS) return
    this.room(this.last)
    this.scroller.scrollTop = this.last
  },
  queueFollow(jump = false) {
    if (!this.follows()) return
    this.jump ||= jump
    if (this.frame || (this.gliding && !this.jump)) return
    this.frame = requestAnimationFrame(() => {
      this.frame = null
      const glide = !this.jump && this.height === this.readingHeight()
      this.jump = false
      if (this.follows()) this.toEnd(glide)
    })
  },
  armSettle() {
    clearTimeout(this.idleTimer)
    this.idleTimer = setTimeout(() => this.settle(), 150)
  },
  stopGlide() {
    clearTimeout(this.idleTimer)
    clearTimeout(this.maxTimer)
    this.gliding = false
  },
  settle() {
    if (!this.gliding) return
    this.stopGlide()
    if (this.gap() > 1) this.queueFollow(true)
  },
  see(row) {
    if (row === this.newest) return
    this.newest = row
    this.tail = []
    for (; row && this.tail.length < 5; row = row.previousElementSibling) if (row.id) this.tail.push(row.id)
    if (this.follows() && !this.restoring) this.saveScroll()
  },
  // How many messages came below the newest row they have had in view.
  tally() {
    const rows = this.el.querySelector("#entries")
    if (this.restoring || this.seeking || this.el.dataset.loading === "true" || this.older() || !rows?.lastElementChild) return 0
    if (this.follows()) {
      this.see(rows.lastElementChild)
      return 0
    }
    const known = this.newest?.isConnected ? this.newest : this.tail.map(id => document.getElementById(id)).find(Boolean)
    const line = (this.dock ? this.dock.getBoundingClientRect().top : this.scroller.getBoundingClientRect().bottom) - 16
    let seen = known, next = known ? known.nextElementSibling : rows.firstElementChild
    while (next && next.getBoundingClientRect().top < line) {
      seen = next
      next = next.nextElementSibling
    }
    if (this.gapped && this.placed) return this.messagesFrom(next)
    this.see(seen || null)
    return this.messagesFrom(next)
  },
  count(n) {
    if (n === this.unread) return
    this.unread = n
    const button = this.pill.querySelector("button")
    const words = n ? n + (n === 1 ? " new message" : " new messages") : ""
    setWords(button.querySelector("[data-words]"), words)
    button.setAttribute("aria-label", (words && words + ". ") + "Jump to latest message")
  },
  viewingHome() {
    const home = document.getElementById("home")
    return !!home && home.getBoundingClientRect().bottom > this.scroller.getBoundingClientRect().top
  },
  // After a press on a card what comes in below shows at once that it is there.
  missed() {
    if (this.paused === null || !this.spacer) return false
    const line = this.scroller.getBoundingClientRect().bottom - this.paused
    return this.spacer.getBoundingClientRect().top - line > NEAR
  },
  pillHidden(pill) {
    return this.viewingHome() ||
      (!this.unread && !this.missed() && this.gap() - this.blank() <= this.scroller.clientHeight + (pill.inert ? 12 : -12))
  },
  // It stands in the composer, which can come after the rows.
  returnButton() {
    const pill = document.getElementById("thread-return")
    if (pill && pill !== this.pill) {
      pill.onpointerdown = e => e.preventDefault()
      pill.onclick = () => this.onSend(true)
      this.unread = null
    }
    return this.pill = pill
  },
  drawPill(immediate = false) {
    const count = this.tally()
    if (this.returnButton()) this.count(count)
    else this.unread = count
    if (this.marked && this.follows() && !this.gliding && !this.restoring) this.dropMark()
    this.drawReturn(immediate)
  },
  // Their last message on this page. The server sends every row between it and the end.
  sentRow() {
    if (this.sent === undefined || (this.sent && !this.sent.isConnected)) {
      const mine = this.el.querySelectorAll("#entries " + SENT)
      this.sent = mine.length ? mine[mine.length - 1].closest("#entries > *") : null
    }
    return this.sent
  },
  // Last turn, from the palette or the turn index. A message above the loaded page comes
  // with the pages between, one at a time, so this never lands on another one.
  jumpSent() {
    if (this.hunt || !this.el.querySelector("#entries")) return
    if (this.older()) return pushAside("last_sent_missing", {why: "newer"})
    const row = this.sentRow()
    if (row) return this.toSent(row)
    this.release()
    this.hunt = {at: performance.now(), left: HUNT_PAGES, from: null, timer: setTimeout(() => this.stopHunt(), HUNT_MS)}
    this.hunting()
  },
  hunting() {
    if (!this.hunt) return
    const row = this.sentRow()
    if (row) {
      this.stopHunt()
      return this.toSent(row)
    }
    // A failed page says so itself, beside its Retry.
    if (document.getElementById("retry-earlier")) return this.stopHunt()
    const btn = document.getElementById("show-earlier")
    const rows = this.el.querySelector("#entries").children
    const from = rows[0]?.id + rows[1]?.id
    if (btn && (btn.disabled || from === this.hunt.from)) return
    if (!btn || this.hunt.left === 0) {
      this.stopHunt()
      return pushAside("last_sent_missing", {why: btn ? "far" : "none"})
    }
    this.hunt.left--
    this.hunt.from = from
    this.readingEarlier = true
    this.earlierAnchor = this.visibleAnchor()
    this.markEarlierBusy(btn)
    pushAside("show_earlier", {})
  },
  stopHunt() {
    if (!this.hunt) return
    clearTimeout(this.hunt.timer)
    this.hunt = null
  },
  toSent(row) {
    window.dispatchEvent(new CustomEvent("ontic:reveal"))
    window.dispatchEvent(new CustomEvent("phx:rail:reveal", {detail: {id: row.id, ring: "[data-bubble]"}}))
  },
  drawReturn(immediate) {
    const pill = this.pill
    if (!pill) return
    const hidden = this.pillHidden(pill)
    if (hidden || immediate || this.paused !== null) {
      clearTimeout(this.pillShowTimer)
      this.pillShowTimer = null
      if (pill.inert !== hidden) this.showReturn(!hidden)
      return
    }
    if (!pill.inert) return
    if (!this.pillShowTimer) {
      this.pillShowTimer = setTimeout(() => {
        this.pillShowTimer = null
        if (!this.gone && this.pill && !this.pillHidden(this.pill)) this.showReturn(true)
      }, PILL_SHOW_DELAY_MS)
    }
  },
  // Beside a question a narrow row gives it a line of its own. The dock grows for it, and the
  // rows they read stay where they are.
  showReturn(shown) {
    this.pill.inert = !shown
    if (this.mode !== "end") this.height = this.readingHeight()
  },
  end() {
    return this.scroller.scrollHeight - this.scroller.clientHeight
  },
  gap() {
    return this.end() - this.scroller.scrollTop
  },
  release() {
    this.mode = "free"
    if (this.gliding) this.scroller.scrollTop = this.scroller.scrollTop
    this.stopGlide()
    cancelAnimationFrame(this.frame)
    this.frame = null
    this.jump = false
    this.down = 0
    this.colAnchor = this.visibleAnchor()
  },
  downward() {
    this.pushedAt = Date.now()
    this.down = Date.now() + 2000
    if (this.mode !== "end" && this.gap() <= NEAR) this.follow()
  },
  follow() {
    // The end of an older part is not the thread's end, so what comes in goes below.
    if (this.held > Date.now() || this.older() || this.locks.size) return
    this.mode = "end"
    this.card = this.paused = null
    this.userScrolledUp = false
    this.move(0)
    this.toEnd(false)
    this.saveScroll()
  },
  toEnd(glide, force = false) {
    if (!force && this.el.dataset.top === "true") return
    this.payShift()
    const s = this.scroller, end = this.end()
    if (!glide) this.stopGlide()
    if (end - s.scrollTop < 1) return
    if (glide && !still() && end - s.scrollTop < s.clientHeight) {
      this.gliding = true
      this.armSettle()
      this.maxTimer = setTimeout(() => this.settle(), 1500)
      s.scrollTo({top: end, behavior: "smooth"})
    } else {
      this.makeRoom()
      s.scrollTop = this.end()
      this.last = s.scrollTop
    }
  },
  aside(el) { return !!el.closest?.("[phx-hook$=Overlay], textarea") },
  onSend(glide = false) {
    this.mode = "end"
    this.userScrolledUp = false
    this.held = 0
    this.down = 0
    this.card = this.paused = null
    this.close()
    this.toEnd(glide, true)
    this.saveScroll()
    this.drawPill(true)
  },
}
